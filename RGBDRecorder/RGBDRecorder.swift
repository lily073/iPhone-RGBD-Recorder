import SwiftUI
import AVFoundation

struct CaptureContext {
    enum Purpose {
        case normal(includeHighResolution: Bool)
        case calibration(folder: String, index: Int)
    }

    let id: String
    let folderName: String
    let date: Date
    let requestID: Int64
    let activeDepthFormatFourCC: String
    let lensPositionAtRequest: Float?
    let orientationLock: OrientationLock
    let captureRotationAngle: Double
    let purpose: Purpose
    var photos: [AVCapturePhoto] = []
    var processingError: Error?

    var includeHighResolution: Bool {
        if case .normal(let enabled) = purpose { return enabled }
        return false
    }
}

/// Which way saved photos are oriented. A fixed lock ignores how the phone is held,
/// so shots aimed straight up (where the device orientation is unreliable) stay consistent.
enum OrientationLock: String, CaseIterable {
    case landscape, portrait, auto

    /// Capture rotation for the back cameras: 0° keeps the sensor's landscape raster (Exif 1),
    /// 90° is upright portrait (Exif 6). nil follows the device orientation.
    var fixedAngle: CGFloat? {
        switch self {
        case .landscape: 0
        case .portrait: 90
        case .auto: nil
        }
    }

    var label: String {
        switch self {
        case .landscape: "横固定"
        case .portrait: "縦固定"
        case .auto: "自動"
        }
    }
}

enum CaptureResolution {
    /// The LiDAR camera's 12MP photo size, used for normal and 12MP calibration captures.
    static let photo12MP = CMVideoDimensions(width: 4032, height: 3024)
    static let photo12MPPixels = Int(photo12MP.width) * Int(photo12MP.height)
    /// A 48MP photo is accepted only when its actual pixel count reaches this value.
    static let minimum48MPPixels = 45_000_000
}

final class RGBDRecorder: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var status = "カメラ準備中"
    @Published var ready = false
    @Published var busy = false
    @Published var highResolutionAvailable = false
    @Published var calibrationMode = false
    @Published var calibrationResolution = 48
    @Published var zipRetryFolder: String?
    @Published var calibrationZIPRetryFolder: String?
    @Published var showingDepth = false
    @Published var captureOrientationAngle: Double?
    @Published var orientationLock: OrientationLock = .landscape
    @Published var depthPreviewImage: CGImage?
    @Published var depthPreviewMessage = "Depth信号を待っています"

    let queue = DispatchQueue(label: "RGBDRecorder.capture")
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    var highResolutionSession: AVCaptureSession?
    var highResolutionOutput: AVCapturePhotoOutput?
    var highResolutionContext: HighResolutionContext?
    // Updated only on the main thread; the capture queue passes these references at mode changes.
    var calibrationPreviewSession: AVCaptureSession?
    var calibrationPreviewCamera: AVCaptureDevice?
    var pendingBaseZIPFolder: String?
    var calibrationFolder: String?
    var calibrationCaptureCount = 0 // Accessed on capture queue.
    let depthOutput = AVCaptureDepthDataOutput()
    let depthQueue = DispatchQueue(label: "RGBDRecorder.depthPreview", qos: .utility)
    var depthPreviewEnabled = false // Accessed only on depthQueue.
    var lastDepthPreviewTime: TimeInterval = 0 // Accessed only on depthQueue.
    var hasDepthOutput = false
    var lastDepthFrameAt: Date?
    var previewGeneration = 0
    weak var previewLayer: AVCaptureVideoPreviewLayer?
    var previewRotationCoordinator: AVCaptureDevice.RotationCoordinator?
    var previewRotationObservation: NSKeyValueObservation?
    var calibrationRotationCoordinator: AVCaptureDevice.RotationCoordinator?
    var calibrationRotationObservation: NSKeyValueObservation?
    var calibrationCaptureRotationObservation: NSKeyValueObservation?
    var captureDevice: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var captureRotationObservation: NSKeyValueObservation?
    private var selectedDepthFormat: OSType?
    var context: CaptureContext?
    let store = CaptureStore()
    let motion = MotionRecorder()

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

            // Request metric Float16 depth even though photo delivery may return disparity.
            let candidates = camera.formats.compactMap { format -> (AVCaptureDevice.Format, AVCaptureDevice.Format, Int)? in
                let video = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                guard Int(video.width) * Int(video.height) <= 3_000_000,
                      format.supportedMaxPhotoDimensions.contains(where: {
                          $0.width == CaptureResolution.photo12MP.width && $0.height == CaptureResolution.photo12MP.height
                      })
                else { return nil }
                let supported = format.supportedDepthDataFormats.filter {
                    CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat16
                }
                guard let depthFormat = supported.max(by: { a, b in
                    let aSize = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                    let bSize = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                    return Int(aSize.width) * Int(aSize.height) < Int(bSize.width) * Int(bSize.height)
                }) else { return nil }
                return (format, depthFormat, Int(video.width) * Int(video.height))
            }
            guard let selected = candidates.max(by: { a, b in
                return a.2 < b.2
            }) else { throw RecorderError.message("12MPとhdepの対応形式がありません") }
            let depthType = CMFormatDescriptionGetMediaSubType(selected.1.formatDescription)
            try camera.lockForConfiguration()
            camera.activeFormat = selected.0
            camera.activeDepthDataFormat = selected.1
            if camera.isGeometricDistortionCorrectionSupported { camera.isGeometricDistortionCorrectionEnabled = false }
            camera.unlockForConfiguration()
            captureDevice = camera
            selectedDepthFormat = depthType
            output.maxPhotoDimensions = CaptureResolution.photo12MP
            guard output.isDepthDataDeliverySupported else { throw RecorderError.message("Depth配信が利用できません") }
            output.isDepthDataDeliveryEnabled = true
            var configuredDepthOutput = false
            if session.canAddOutput(depthOutput) {
                depthOutput.isFilteringEnabled = false
                depthOutput.alwaysDiscardsLateDepthData = true
                depthOutput.setDelegate(self, callbackQueue: depthQueue)
                session.addOutput(depthOutput)
                configuredDepthOutput = true
            }
            session.commitConfiguration(); configurationOpen = false
            DispatchQueue.main.async { self.hasDepthOutput = configuredDepthOutput }
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
            captureRotationObservation = rotationCoordinator?.observe(
                \.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]
            ) { [weak self] coordinator, _ in
                let angle = Double(coordinator.videoRotationAngleForHorizonLevelCapture)
                DispatchQueue.main.async {
                    guard let self, !self.calibrationMode || self.calibrationResolution != 48 else { return }
                    self.captureOrientationAngle = angle
                }
            }
            configurePreviewRotation()
            session.startRunning()
            motion.start()
            var cleanupErrors: [String] = []
            do { try store.discardIncompleteArchives() }
            catch { cleanupErrors.append("未完成のZIPを削除できません: \(error.localizedDescription)") }
            do { try store.discardIncompleteCaptures() }
            catch { cleanupErrors.append("未確定の通常撮影を削除できません: \(error.localizedDescription)") }
            do { try store.discardIncompleteCalibrationSessions() }
            catch { cleanupErrors.append("未確定の較正撮影を削除できません: \(error.localizedDescription)") }
            let highAvailable = self.highResolutionCamera() != nil
            let pendingZIP = self.store.folderNeedingZIP()
            let pendingCalibrationZIP = self.store.calibrationFolderNeedingZIP()
            DispatchQueue.main.async {
                self.highResolutionAvailable = highAvailable
                self.zipRetryFolder = pendingZIP
                self.calibrationZIPRetryFolder = pendingCalibrationZIP
            }
            // The successful device probe waited for the photo/depth pipeline to settle.
            queue.asyncAfter(deadline: .now() + 2) {
                DispatchQueue.main.async { self.ready = true; self.status = cleanupErrors.joined(separator: "。") }
            }
        } catch {
            if configurationOpen { session.commitConfiguration() }
            show("初期化失敗: \(error.localizedDescription)")
        }
    }

    func restoreCaptureOrientationIndicator() {
        guard let rotationCoordinator else { return }
        captureOrientationAngle = Double(rotationCoordinator.videoRotationAngleForHorizonLevelCapture)
    }

    func capture(includeHighResolution: Bool = false) {
        guard ready, !busy, (!calibrationMode || calibrationResolution == 12) else { return }
        busy = true
        status = calibrationMode ? "較正用12MP撮影中" : "RGB＋Depth撮影中"
        let calibration12 = calibrationMode && calibrationResolution == 12
        let lock = orientationLock
        queue.async {
            guard self.context == nil, self.highResolutionContext == nil, self.session.isRunning else {
                self.finish("カメラが準備できていません"); return
            }
            guard !includeHighResolution || self.highResolutionCamera() != nil else {
                self.finish("この端末では48MP追加撮影を利用できません"); return
            }
            guard let coordinator = self.rotationCoordinator,
                  let connection = self.output.connection(with: .video) else {
                self.finish("撮影向きを取得できません"); return
            }
            let angle = lock.fixedAngle ?? coordinator.videoRotationAngleForHorizonLevelCapture
            guard connection.isVideoRotationAngleSupported(angle) else {
                self.finish("撮影向き\(angle)°に対応していません"); return
            }
            connection.videoRotationAngle = angle
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            settings.maxPhotoDimensions = CaptureResolution.photo12MP
            settings.photoQualityPrioritization = .quality
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = false
            settings.isDepthDataFiltered = false
            let date = Date()
            let activeDepthFormatFourCC = self.captureDevice?.activeDepthDataFormat
                .map { fourCC(CMFormatDescriptionGetMediaSubType($0.formatDescription)) } ?? "unknown"
            let calibrationFolder = calibration12 ? self.calibrationFolder : nil
            guard !calibration12 || calibrationFolder != nil else {
                self.finish("較正フォルダがありません"); return
            }
            let calibrationIndex = calibrationFolder == nil ? 0 : self.calibrationCaptureCount + 1
            // A 12MP calibration shot is saved into the session folder, so it needs no capture folder name.
            let folderName = calibrationFolder ?? self.store.nextFolderName(for: date)
            if includeHighResolution {
                do { try self.store.beginFollowupCapture(folderName: folderName) }
                catch { self.finish("48MP追加撮影の準備失敗: \(error.localizedDescription)"); return }
            }
            let purpose: CaptureContext.Purpose = calibrationFolder.map {
                .calibration(folder: $0, index: calibrationIndex)
            } ?? .normal(includeHighResolution: includeHighResolution)
            self.context = CaptureContext(id: UUID().uuidString, folderName: folderName,
                                          date: date, requestID: settings.uniqueID,
                                          activeDepthFormatFourCC: activeDepthFormatFourCC,
                                          lensPositionAtRequest: self.captureDevice?.lensPosition,
                                          orientationLock: lock,
                                          captureRotationAngle: Double(angle),
                                          purpose: purpose)
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            if output === self.highResolutionOutput {
                self.highResolutionContext?.photo = photo
                if let error { self.highResolutionContext?.processingError = error }
                return
            }
            guard self.context != nil else { return }
            self.context?.photos.append(photo)
            if let error { self.context?.processingError = error }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        queue.async {
            if output === self.highResolutionOutput {
                self.finishHighResolutionCapture(resolvedSettings: resolvedSettings, error: error)
                return
            }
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
                let hostTime = self.hostSeconds(photo.timestamp, session: self.session)
                if case .calibration(let folder, let index) = context.purpose {
                    try self.store.saveCalibration12(photo, folderName: folder,
                                                          index: index,
                                                          requestedAt: context.date,
                                                          capturedHostTime: hostTime,
                                                          lensPosition: context.lensPositionAtRequest)
                    self.calibrationCaptureCount = index
                    self.finish("較正用12MP撮影済み: \(index)枚。通常撮影に戻るとZIPを作成します")
                    return
                }
                let gravity = self.motion.gravityRecord(atHostTime: hostTime)
                let zipError = try self.store.save(photo: photo, context: context, gravity: gravity,
                                                   selectedDepthFormat: self.selectedDepthFormat,
                                                   capturedHostTime: hostTime,
                                                   deferZIP: context.includeHighResolution)
                if zipError != nil { DispatchQueue.main.async { self.zipRetryFolder = context.folderName } }
                if context.includeHighResolution {
                    self.pendingBaseZIPFolder = context.folderName
                    self.startHighResolutionCapture(for: context, baseZIPError: zipError)
                } else {
                    self.finish("保存完了: \(context.folderName)" +
                                self.zipFailureSuffix(zipError))
                }
            } catch {
                if context.includeHighResolution {
                    self.store.cancelFollowupCapture(folderName: context.folderName)
                }
                self.finish("保存失敗: \(error.localizedDescription)")
            }
        }
    }

    func retryZIP() {
        guard !busy, let folder = zipRetryFolder else { return }
        busy = true
        status = "ZIPを再作成中"
        queue.async {
            do {
                try self.store.retryZIP(folderName: folder)
                let next = self.store.folderNeedingZIP()
                DispatchQueue.main.async { self.zipRetryFolder = next }
                self.finish("ZIP再作成完了: \(folder)")
            } catch {
                self.finish("ZIP再作成失敗: \(error.localizedDescription)")
            }
        }
    }

    /// Converts a capture timestamp to host-clock seconds, the clock CoreMotion timestamps use.
    func hostSeconds(_ time: CMTime, session captureSession: AVCaptureSession?) -> TimeInterval? {
        guard time.isValid, time.isNumeric else { return nil }
        let host = CMClockGetHostTimeClock()
        let converted = CMSyncConvertTime(time, from: captureSession?.synchronizationClock ?? host, to: host)
        return converted.isValid ? CMTimeGetSeconds(converted) : nil
    }

    func zipFailureSuffix(_ error: String?) -> String {
        error.map { "。ZIPなし: \($0)" } ?? ""
    }

    func finish(_ message: String) {
        DispatchQueue.main.async { self.status = message; self.busy = false }
    }
    func show(_ message: String) { DispatchQueue.main.async { self.status = message } }
}

enum RecorderError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

func fourCC(_ value: FourCharCode) -> String {
    String((0..<4).map { Character(UnicodeScalar((value >> (24 - $0 * 8)) & 0xff) ?? "?") })
}

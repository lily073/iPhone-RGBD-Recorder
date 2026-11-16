import SwiftUI
import AVFoundation

struct CaptureContext {
    let id: String
    let folderName: String
    let date: Date
    let requestID: Int64
    let activeDepthFormatFourCC: String
    var photos: [AVCapturePhoto] = []
    var processingError: Error?
}

final class RGBDRecorder: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var status = "カメラ準備中"
    @Published var ready = false
    @Published var busy = false
    @Published var showingDepth = false
    @Published var depthPreviewImage: CGImage?
    @Published var depthPreviewMessage = "Depth信号を待っています"

    private let queue = DispatchQueue(label: "RGBDRecorder.capture")
    private let session = AVCaptureSession()
    var previewSession: AVCaptureSession { session }
    private let output = AVCapturePhotoOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private let depthQueue = DispatchQueue(label: "RGBDRecorder.depthPreview", qos: .utility)
    var depthPreviewEnabled = false // Accessed only on depthQueue.
    var lastDepthPreviewTime: TimeInterval = 0 // Accessed only on depthQueue.
    private var hasDepthOutput = false
    private var lastDepthFrameAt: Date?
    private var previewGeneration = 0
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var previewRotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureDevice: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var selectedDepthFormat: OSType?
    private var context: CaptureContext?
    private let store = CaptureStore()
    private let motion = MotionRecorder()

    func attachPreview(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        layer.session = session
        layer.videoGravity = .resizeAspect
        queue.async { self.configurePreviewRotation() }
    }

    private func configurePreviewRotation() {
        guard let camera = captureDevice else { return }
        DispatchQueue.main.async { [self] in
            guard let layer = self.previewLayer else { return }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: layer)
            self.previewRotationCoordinator = coordinator
            self.previewRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self, weak layer] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async {
                    if let connection = layer?.connection, connection.isVideoRotationAngleSupported(angle) {
                        connection.videoRotationAngle = angle
                    }
                }
                self?.queue.async {
                    guard let connection = self?.depthOutput.connection(with: .depthData),
                          connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            }
        }
    }

    func togglePreview() {
        showingDepth.toggle()
        previewGeneration += 1
        let enabled = showingDepth
        depthQueue.async { self.depthPreviewEnabled = enabled }
        if enabled {
            depthPreviewImage = nil
            lastDepthFrameAt = nil
            depthPreviewMessage = hasDepthOutput ? "Depth信号を待っています" : "Depthプレビューを取得できません"
            if hasDepthOutput {
                checkDepthPreview(generation: previewGeneration)
            }
        }
    }

    func receivedDepthPreviewFrame(_ image: CGImage) {
        guard showingDepth else { return }
        depthPreviewImage = image
        lastDepthFrameAt = Date()
        depthPreviewMessage = "近: 明るい  ·  遠: 暗い  ·  無効画素: 市松模様"
    }

    private func checkDepthPreview(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.showingDepth, self.previewGeneration == generation else { return }
            if self.lastDepthFrameAt.map({ Date().timeIntervalSince($0) > 3 }) ?? true {
                self.depthPreviewImage = nil
                self.depthPreviewMessage = "Depthプレビューを取得できません"
            }
            self.checkDepthPreview(generation: generation)
        }
    }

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
                      format.supportedMaxPhotoDimensions.contains(where: { $0.width == 4032 && $0.height == 3024 })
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
            output.maxPhotoDimensions = CMVideoDimensions(width: 4032, height: 3024)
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
            configurePreviewRotation()
            session.startRunning()
            motion.start()
            // The successful device probe waited for the photo/depth pipeline to settle.
            queue.asyncAfter(deadline: .now() + 2) {
                DispatchQueue.main.async { self.ready = true; self.status = "" }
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
            let activeDepthFormatFourCC = self.captureDevice?.activeDepthDataFormat
                .map { fourCC(CMFormatDescriptionGetMediaSubType($0.formatDescription)) } ?? "unknown"
            self.context = CaptureContext(id: UUID().uuidString, folderName: self.store.nextFolderName(for: date),
                                          date: date, requestID: settings.uniqueID,
                                          activeDepthFormatFourCC: activeDepthFormatFourCC)
            self.output.capturePhoto(with: settings, delegate: self)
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
                let gravity = self.motion.gravityRecord(atHostTime: self.hostSeconds(photo.timestamp))
                let zipError = try self.store.save(photo: photo, context: context, gravity: gravity,
                                                   selectedDepthFormat: self.selectedDepthFormat)
                    .map { "\nZIP作成失敗: \($0)" } ?? ""
                self.finish("保存完了: \(context.folderName)\(zipError)")
            } catch {
                self.finish("保存失敗: \(error.localizedDescription)")
            }
        }
    }

    /// Converts a capture timestamp to host-clock seconds, the clock CoreMotion timestamps use.
    private func hostSeconds(_ time: CMTime) -> TimeInterval? {
        guard time.isValid, time.isNumeric else { return nil }
        let host = CMClockGetHostTimeClock()
        let converted = CMSyncConvertTime(time, from: session.synchronizationClock ?? host, to: host)
        return converted.isValid ? CMTimeGetSeconds(converted) : nil
    }

    private func finish(_ message: String) {
        DispatchQueue.main.async { self.status = message; self.busy = false }
    }
    private func show(_ message: String) { DispatchQueue.main.async { self.status = message } }
}

enum RecorderError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

func fourCC(_ value: FourCharCode) -> String {
    String((0..<4).map { Character(UnicodeScalar((value >> (24 - $0 * 8)) & 0xff) ?? "?") })
}

import SwiftUI
import AVFoundation

struct CaptureContext {
    let id: String
    let folderName: String
    let date: Date
    let requestID: Int64
    let activeDepthFormatFourCC: String
    let includeHighResolution: Bool
    let calibrationFolder: String?
    let calibrationIndex: Int
    var photos: [AVCapturePhoto] = []
    var processingError: Error?
}

private struct HighResolutionContext {
    enum Mode { case processed, proRAW }
    enum Purpose { case normal, calibration }
    let captureID: String
    let folderName: String
    let purpose: Purpose
    let calibrationIndex: Int
    let baseZIPError: String?
    var requestID: Int64
    var requestedAt: Date
    let requestedDimensions: CMVideoDimensions
    var mode: Mode = .processed
    var photo: AVCapturePhoto?
    var processingError: Error?
    var zoomFactorAtRequest: Double? = nil
    var lensPositionAtRequest: Float? = nil
    var retryCount = 0
}

final class RGBDRecorder: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var status = "カメラ準備中"
    @Published var ready = false
    @Published var busy = false
    @Published var highResolutionAvailable = false
    @Published var calibrationMode = false
    @Published var calibrationResolution = 48
    @Published var calibrationCount = 0
    @Published var zipRetryFolder: String?
    @Published var calibrationZIPRetryFolder: String?
    @Published var showingDepth = false
    @Published var depthPreviewImage: CGImage?
    @Published var depthPreviewMessage = "Depth信号を待っています"

    private let queue = DispatchQueue(label: "RGBDRecorder.capture")
    private let session = AVCaptureSession()
    var previewSession: AVCaptureSession { session }
    private let output = AVCapturePhotoOutput()
    private var highResolutionSession: AVCaptureSession?
    private var highResolutionOutput: AVCapturePhotoOutput?
    private var highResolutionContext: HighResolutionContext?
    private var pendingBaseZIPFolder: String?
    private var calibrationFolder: String?
    private var calibrationCaptureCount = 0 // Accessed on capture queue.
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
    private var calibrationRotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var calibrationRotationObservation: NSKeyValueObservation?
    private var captureDevice: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var selectedDepthFormat: OSType?
    private var context: CaptureContext?
    private let store = CaptureStore()
    private let motion = MotionRecorder()

    func attachPreview(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        layer.session = calibrationMode && calibrationResolution == 48 ? highResolutionSession : session
        layer.videoGravity = .resizeAspect
        if calibrationMode && calibrationResolution == 48 {
            if let camera = highResolutionDevice() {
                let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: layer)
                calibrationRotationCoordinator = coordinator
                calibrationRotationObservation = coordinator.observe(
                    \.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]
                ) { [weak layer] coordinator, _ in
                    let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                    DispatchQueue.main.async {
                        if let connection = layer?.connection, connection.isVideoRotationAngleSupported(angle) {
                            connection.videoRotationAngle = angle
                        }
                    }
                }
            }
        } else {
            queue.async { self.configurePreviewRotation() }
        }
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
            guard let self, self.showingDepth, !self.calibrationMode,
                  self.previewGeneration == generation else { return }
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
            let highAvailable = self.highResolutionFormat() != nil
            let pendingZIP = self.store.folderNeedingZIP()
            let pendingCalibrationZIP = self.store.calibrationFolderNeedingZIP()
            DispatchQueue.main.async {
                self.highResolutionAvailable = highAvailable
                self.zipRetryFolder = pendingZIP
                self.calibrationZIPRetryFolder = pendingCalibrationZIP
            }
            // The successful device probe waited for the photo/depth pipeline to settle.
            queue.asyncAfter(deadline: .now() + 2) {
                DispatchQueue.main.async { self.ready = true; self.status = "" }
            }
        } catch {
            if configurationOpen { session.commitConfiguration() }
            show("初期化失敗: \(error.localizedDescription)")
        }
    }

    func capture(includeHighResolution: Bool = false) {
        guard ready, !busy, (!calibrationMode || calibrationResolution == 12) else { return }
        busy = true
        status = calibrationMode ? "較正用12MP撮影中" : "RGB＋Depth撮影中"
        let calibration12 = calibrationMode && calibrationResolution == 12
        queue.async {
            guard self.context == nil, self.highResolutionContext == nil, self.session.isRunning else {
                self.finish("カメラが準備できていません"); return
            }
            guard !includeHighResolution || self.highResolutionFormat() != nil else {
                self.finish("この端末では48MP追加撮影を利用できません"); return
            }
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
            let calibrationFolder = calibration12 ? self.calibrationFolder : nil
            guard !calibration12 || calibrationFolder != nil else {
                self.finish("較正フォルダがありません"); return
            }
            let calibrationIndex = calibrationFolder == nil ? 0 : self.calibrationCaptureCount + 1
            self.context = CaptureContext(id: UUID().uuidString, folderName: self.store.nextFolderName(for: date),
                                          date: date, requestID: settings.uniqueID,
                                          activeDepthFormatFourCC: activeDepthFormatFourCC,
                                          includeHighResolution: includeHighResolution,
                                          calibrationFolder: calibrationFolder,
                                          calibrationIndex: calibrationIndex)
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
                if let folder = context.calibrationFolder {
                    let zipError = try self.store.saveCalibration12Photo(photo, folderName: folder,
                                                                         index: context.calibrationIndex,
                                                                         requestedAt: context.date,
                                                                         capturedHostTime: hostTime)
                    self.calibrationCaptureCount = context.calibrationIndex
                    let pending = self.store.calibrationFolderNeedingZIP()
                    DispatchQueue.main.async {
                        self.calibrationCount = context.calibrationIndex
                        self.calibrationZIPRetryFolder = pending
                    }
                    self.finish("較正用12MP保存完了: \(context.calibrationIndex)枚" +
                                (zipError.map { "。ZIPなし: \($0)" } ?? ""))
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
                                (zipError.map { "。ZIPなし: \($0)" } ?? ""))
                }
            } catch {
                self.finish("保存失敗: \(error.localizedDescription)")
            }
        }
    }

    private func preferredHighResolutionDimensions(_ supported: [CMVideoDimensions]) -> CMVideoDimensions? {
        supported.filter { (45_000_000...55_000_000).contains(Int($0.width) * Int($0.height)) }
            .min { abs(Int($0.width) * Int($0.height) - 48_000_000) <
                   abs(Int($1.width) * Int($1.height) - 48_000_000) }
    }

    private func highResolutionFormat() -> AVCaptureDevice? {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else { return nil }
        return camera.formats.contains {
            preferredHighResolutionDimensions($0.supportedMaxPhotoDimensions) != nil
        } ? camera : nil
    }

    private func startHighResolutionCapture(for capture: CaptureContext, baseZIPError: String?) {
        show("12MP＋Depth保存完了。48MPを追加撮影中…端末を動かさないでください")
        session.stopRunning()
        do {
            let dimensions = try configureHighResolutionSession()
            let proRAW = highResolutionOutput?.isAppleProRAWEnabled == true &&
                highResolutionOutput?.availableRawPhotoPixelFormatTypes.contains(where: {
                    AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
                }) == true
            highResolutionContext = HighResolutionContext(captureID: capture.id, folderName: capture.folderName,
                                                          purpose: .normal, calibrationIndex: 0,
                                                          baseZIPError: baseZIPError,
                                                          requestID: 0, requestedAt: Date(),
                                                          requestedDimensions: dimensions,
                                                          mode: proRAW ? .proRAW : .processed)
            // The newly started wide-camera pipeline can initially deliver a 12MP RAW frame.
            // Allow it to settle before preparing and requesting the 48MP photo.
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.highResolutionContext?.captureID == capture.id,
                      self.highResolutionSession?.isRunning == true else { return }
                do { try self.prepareHighResolutionPhoto() }
                catch { self.finishHighResolutionWithError("48MP撮影失敗: \(error.localizedDescription)") }
            }
        } catch {
            recoverFromHighResolution("48MP追加撮影失敗: \(error.localizedDescription)。12MP＋Depthは保存済み: \(capture.folderName)" +
                                      (baseZIPError.map { "。ZIPなし: \($0)" } ?? ""))
        }
    }

    private func configureHighResolutionSession() throws -> CMVideoDimensions {
        guard let camera = highResolutionFormat() else {
            throw RecorderError.message("48MP対応形式が見つかりません")
        }
        let highSession = AVCaptureSession()
        let highOutput = AVCapturePhotoOutput()
        highSession.beginConfiguration()
        highSession.sessionPreset = .photo
        let input = try AVCaptureDeviceInput(device: camera)
        guard highSession.canAddInput(input), highSession.canAddOutput(highOutput) else {
            throw RecorderError.message("48MPカメラを構成できません")
        }
        highSession.addInput(input)
        highSession.addOutput(highOutput)
        highOutput.isContentAwareDistortionCorrectionEnabled = false
        highOutput.isAppleProRAWEnabled = highOutput.isAppleProRAWSupported
        try camera.lockForConfiguration()
        if camera.isGeometricDistortionCorrectionSupported {
            camera.isGeometricDistortionCorrectionEnabled = false
        }
        camera.unlockForConfiguration()
        // Assigning activeFormat here changes the session preset to inputPriority.
        guard let dimensions = preferredHighResolutionDimensions(
            camera.activeFormat.supportedMaxPhotoDimensions) else {
            throw RecorderError.message("写真用プリセットで48MP形式を利用できません")
        }
        highOutput.maxPhotoQualityPrioritization = .quality
        highOutput.maxPhotoDimensions = dimensions
        highSession.commitConfiguration()
        guard highSession.sessionPreset == .photo else {
            throw RecorderError.message("48MP写真用プリセットを維持できません")
        }
        highResolutionSession = highSession
        highResolutionOutput = highOutput
        highSession.startRunning()
        guard highSession.isRunning, highOutput.connection(with: .video) != nil else {
            throw RecorderError.message("48MP撮影を開始できません")
        }
        return dimensions
    }

    private func prepareHighResolutionPhoto() throws {
        guard let highOutput = highResolutionOutput, let camera = highResolutionDevice(),
              var context = highResolutionContext else {
            throw RecorderError.message("48MP撮影セッションがありません")
        }
        let connection = highOutput.connection(with: .video)!
        let angle = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
            .videoRotationAngleForHorizonLevelCapture
        guard connection.isVideoRotationAngleSupported(angle) else {
            throw RecorderError.message("48MP撮影向き\(angle)°に対応していません")
        }
        connection.videoRotationAngle = angle
        let settings: AVCapturePhotoSettings
        if context.mode == .proRAW {
            guard let format = highOutput.availableRawPhotoPixelFormatTypes.first(where: {
                AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
            }) else { throw RecorderError.message("ProRAW形式が利用できません") }
            settings = AVCapturePhotoSettings(rawPixelFormatType: format)
        } else {
            guard highOutput.availablePhotoCodecTypes.contains(.jpeg) else {
                throw RecorderError.message("JPEG形式が利用できません")
            }
            settings = AVCapturePhotoSettings()
        }
        settings.maxPhotoDimensions = context.requestedDimensions
        settings.photoQualityPrioritization = .quality
        context.requestID = settings.uniqueID
        context.photo = nil
        context.processingError = nil
        highResolutionContext = context
        let prepare: AVCapturePhotoSettings
        if context.mode == .proRAW {
            prepare = AVCapturePhotoSettings(rawPixelFormatType: settings.rawPhotoPixelFormatType)
        } else {
            prepare = AVCapturePhotoSettings()
        }
        prepare.maxPhotoDimensions = context.requestedDimensions
        prepare.photoQualityPrioritization = .quality
        highOutput.setPreparedPhotoSettingsArray([prepare]) { [weak self] prepared, error in
            guard let self else { return }
            self.queue.async {
                guard self.highResolutionContext?.requestID == settings.uniqueID else { return }
                if let error {
                    self.finishHighResolutionWithError("48MP撮影準備失敗: \(error.localizedDescription)")
                } else if !prepared || self.highResolutionSession?.isRunning != true {
                    self.finishHighResolutionWithError("48MP撮影準備に失敗しました")
                } else {
                    self.highResolutionContext?.requestedAt = Date()
                    if let camera = self.highResolutionDevice() {
                        self.highResolutionContext?.zoomFactorAtRequest = Double(camera.videoZoomFactor)
                        self.highResolutionContext?.lensPositionAtRequest = camera.lensPosition
                    }
                    highOutput.capturePhoto(with: settings, delegate: self)
                }
            }
        }
    }

    private func highResolutionDevice() -> AVCaptureDevice? {
        (highResolutionSession?.inputs.first as? AVCaptureDeviceInput)?.device
    }

    private func finishHighResolutionCapture(resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        guard let context = highResolutionContext else { return }
        do {
            if let error { throw error }
            if let error = context.processingError { throw error }
            guard resolvedSettings.uniqueID == context.requestID,
                  let photo = context.photo, photo.resolvedSettings.uniqueID == context.requestID else {
                throw RecorderError.message("48MP撮影要求IDが一致しません")
            }
            if context.mode == .proRAW {
                let dimensions = resolvedSettings.rawPhotoDimensions
                if Int(dimensions.width) * Int(dimensions.height) < 45_000_000,
                   context.retryCount == 0 {
                    highResolutionContext?.retryCount = 1
                    show("48MPカメラの準備を待って再撮影中…")
                    queue.asyncAfter(deadline: .now() + 0.75) { [weak self] in
                        guard let self, self.highResolutionContext?.requestID == context.requestID else { return }
                        do { try self.prepareHighResolutionPhoto() }
                        catch { self.finishHighResolutionWithError("48MP再撮影失敗: \(error.localizedDescription)") }
                    }
                    return
                }
                guard Int(dimensions.width) * Int(dimensions.height) >= 45_000_000 else {
                    throw RecorderError.message("ProRAWの実解像度が\(dimensions.width)×\(dimensions.height)です")
                }
            }
            let hostTime = hostSeconds(photo.timestamp, session: highResolutionSession)
            if context.purpose == .calibration {
                let zipError = try store.saveCalibrationPhoto(photo, proRAW: context.mode == .proRAW,
                                                               folderName: context.folderName,
                                                               index: context.calibrationIndex,
                                                               requestedAt: context.requestedAt,
                                                               capturedHostTime: hostTime,
                                                               zoomFactor: context.zoomFactorAtRequest,
                                                               lensPosition: context.lensPositionAtRequest)
                highResolutionContext = nil
                calibrationCaptureCount = context.calibrationIndex
                let pending = store.calibrationFolderNeedingZIP()
                DispatchQueue.main.async {
                    self.calibrationCount = context.calibrationIndex
                    self.calibrationZIPRetryFolder = pending
                }
                finish("較正用48MP保存完了: \(context.calibrationIndex)枚" +
                       (zipError.map { "。ZIPなし: \($0)" } ?? ""))
                return
            }
            let zipError: String?
            if context.mode == .proRAW {
                zipError = try store.appendHighResolution(rawPhoto: photo, captureID: context.captureID,
                                                          folderName: context.folderName,
                                                          requestedAt: context.requestedAt,
                                                          capturedHostTime: hostTime,
                                                          gravity: highResolutionGravity(atHostTime: hostTime),
                                                          zoomFactor: context.zoomFactorAtRequest,
                                                          lensPosition: context.lensPositionAtRequest)
            } else {
                zipError = try store.appendHighResolution(photo: photo, captureID: context.captureID,
                                                          folderName: context.folderName,
                                                          requestedAt: context.requestedAt,
                                                          capturedHostTime: hostTime,
                                                          gravity: highResolutionGravity(atHostTime: hostTime),
                                                          zoomFactor: context.zoomFactorAtRequest,
                                                          lensPosition: context.lensPositionAtRequest)
            }
            let pendingZIP = store.folderNeedingZIP()
            DispatchQueue.main.async { self.zipRetryFolder = pendingZIP }
            let zipMessage = zipError.map { "。ZIP更新失敗: \($0)" } ?? ""
            let method = context.mode == .proRAW ? "（ProRAWからRGB生成）" : ""
            pendingBaseZIPFolder = nil
            recoverFromHighResolution("48MP追加撮影・保存完了\(method): \(context.folderName)\(zipMessage)")
        } catch {
            let requested = context.requestedDimensions
            finishHighResolutionWithError("48MP撮影失敗: \(error.localizedDescription)。要求\(requested.width)×\(requested.height)")
        }
    }

    private func finishHighResolutionWithError(_ message: String) {
        guard let context = highResolutionContext else { recoverFromHighResolution(message); return }
        if context.purpose == .calibration {
            highResolutionContext = nil
            finish(message)
        } else {
            recoverFromHighResolution("\(message)。12MP＋Depthは保存済み: \(context.folderName)" +
                                      (context.baseZIPError.map { "。ZIPなし: \($0)" } ?? ""))
        }
    }

    func startCalibration12() {
        guard ready, !busy, !calibrationMode else { return }
        busy = true
        status = "12MP較正モードを準備中"
        queue.async {
            guard self.context == nil, self.session.isRunning else {
                self.finish("カメラが準備できていません"); return
            }
            do {
                self.calibrationFolder = try self.store.newCalibrationFolder(resolution: 12)
                self.calibrationCaptureCount = 0
                DispatchQueue.main.async {
                    self.showingDepth = false
                    self.previewGeneration += 1
                    self.depthQueue.async { self.depthPreviewEnabled = false }
                    self.calibrationCount = 0
                    self.calibrationResolution = 12
                    self.calibrationMode = true
                    self.status = "12MP較正モード: ボードの位置・傾きを変えて撮影"
                    self.busy = false
                }
            } catch {
                self.finish("12MP較正モード開始失敗: \(error.localizedDescription)")
            }
        }
    }

    func startCalibration() {
        guard ready, !busy, !calibrationMode, highResolutionAvailable else { return }
        busy = true
        status = "48MP較正モードを準備中"
        queue.async {
            guard self.context == nil, self.session.isRunning else {
                self.finish("カメラが準備できていません"); return
            }
            self.session.stopRunning()
            do {
                _ = try self.configureHighResolutionSession()
                let folder = try self.store.newCalibrationFolder(resolution: 48)
                self.calibrationFolder = folder
                self.calibrationCaptureCount = 0
                guard self.highResolutionSession != nil else {
                    throw RecorderError.message("48MP撮影セッションがありません")
                }
                DispatchQueue.main.async {
                    self.showingDepth = false
                    self.previewGeneration += 1
                    self.depthQueue.async { self.depthPreviewEnabled = false }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        self.calibrationCount = 0
                        self.calibrationResolution = 48
                        self.calibrationMode = true
                        self.status = "48MP較正モード: ボードの位置・傾きを変えて撮影"
                        self.busy = false
                    }
                }
            } catch {
                self.recoverFromHighResolution("較正モード開始失敗: \(error.localizedDescription)")
            }
        }
    }

    func captureCalibration() {
        guard calibrationMode, !busy else { return }
        busy = true
        status = "較正用48MP撮影中"
        queue.async {
            guard let folder = self.calibrationFolder, self.highResolutionContext == nil,
                  let output = self.highResolutionOutput, self.highResolutionSession?.isRunning == true else {
                self.finish("48MP撮影セッションがありません"); return
            }
            let dimensions = output.maxPhotoDimensions
            let proRAW = output.isAppleProRAWEnabled &&
                output.availableRawPhotoPixelFormatTypes.contains {
                    AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
                }
            self.highResolutionContext = HighResolutionContext(captureID: "", folderName: folder,
                                                               purpose: .calibration,
                                                               calibrationIndex: self.calibrationCaptureCount + 1,
                                                               baseZIPError: nil,
                                                               requestID: 0, requestedAt: Date(),
                                                               requestedDimensions: dimensions,
                                                               mode: proRAW ? .proRAW : .processed)
            do { try self.prepareHighResolutionPhoto() }
            catch { self.finishHighResolutionWithError("較正用48MP撮影失敗: \(error.localizedDescription)") }
        }
    }

    func stopCalibration() {
        guard calibrationMode, !busy else { return }
        busy = true
        if calibrationResolution == 12 {
            queue.async {
                let folder = self.calibrationFolder
                self.calibrationFolder = nil
                DispatchQueue.main.async {
                    self.calibrationMode = false
                    self.status = "較正用写真をCalibration/\(folder ?? "")に保存しました"
                    self.busy = false
                }
            }
            return
        }
        queue.async {
            let folder = self.calibrationFolder
            self.calibrationFolder = nil
            self.highResolutionSession?.stopRunning()
            self.highResolutionSession = nil
            self.highResolutionOutput = nil
            DispatchQueue.main.sync {
                self.calibrationRotationObservation = nil
                self.calibrationRotationCoordinator = nil
                self.calibrationMode = false
                self.ready = false
                self.status = "LiDARプレビューを再開中"
            }
            self.session.startRunning()
            self.configurePreviewRotation()
            self.queue.asyncAfter(deadline: .now() + 2) {
                let running = self.session.isRunning
                DispatchQueue.main.async { self.ready = running }
                self.finish(running ? "較正用写真をCalibration/\(folder ?? "")に保存しました" :
                            "較正モードを終了しました。LiDARプレビューの再開に失敗しました")
            }
        }
    }

    func retryZIP() {
        guard !busy, let folder = zipRetryFolder else { return }
        busy = true
        status = "ZIPを再作成中"
        queue.async {
            do {
                try self.store.rebuildZIP(folderName: folder)
                let next = self.store.folderNeedingZIP()
                DispatchQueue.main.async { self.zipRetryFolder = next }
                self.finish("ZIP再作成完了: \(folder)")
            } catch {
                self.finish("ZIP再作成失敗: \(error.localizedDescription)")
            }
        }
    }

    func retryCalibrationZIP() {
        guard !busy, let folder = calibrationZIPRetryFolder else { return }
        busy = true
        status = "較正用ZIPを再作成中"
        queue.async {
            do {
                try self.store.rebuildCalibrationZIP(folderName: folder)
                let next = self.store.calibrationFolderNeedingZIP()
                DispatchQueue.main.async { self.calibrationZIPRetryFolder = next }
                self.finish("較正用ZIP再作成完了: \(folder)")
            } catch {
                self.finish("較正用ZIP再作成失敗: \(error.localizedDescription)")
            }
        }
    }

    private func recoverFromHighResolution(_ message: String) {
        var result = message
        if let folder = pendingBaseZIPFolder {
            pendingBaseZIPFolder = nil
            do { try store.rebuildZIP(folderName: folder) }
            catch { result += "。12MPのZIP作成失敗: \(error.localizedDescription)" }
            let pending = store.folderNeedingZIP()
            DispatchQueue.main.async { self.zipRetryFolder = pending }
        }
        highResolutionSession?.stopRunning()
        highResolutionSession = nil
        highResolutionOutput = nil
        highResolutionContext = nil
        session.startRunning()
        if !session.isRunning { DispatchQueue.main.async { self.ready = false } }
        finish(session.isRunning ? result : "\(result)。LiDARプレビューの再開に失敗しました")
    }

    /// Converts a capture timestamp to host-clock seconds, the clock CoreMotion timestamps use.
    private func hostSeconds(_ time: CMTime, session captureSession: AVCaptureSession?) -> TimeInterval? {
        guard time.isValid, time.isNumeric else { return nil }
        let host = CMClockGetHostTimeClock()
        let converted = CMSyncConvertTime(time, from: captureSession?.synchronizationClock ?? host, to: host)
        return converted.isValid ? CMTimeGetSeconds(converted) : nil
    }

    private func highResolutionGravity(atHostTime time: TimeInterval?) -> [String: Any] {
        var record = motion.gravityRecord(atHostTime: time)
        record["camera_frame_definition"] =
            "Back wide camera native unrotated axes; not the oriented rgb_48mp.jpg pixel axes"
        return record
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

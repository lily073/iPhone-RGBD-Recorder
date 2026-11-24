import Foundation
import AVFoundation

struct HighResolutionContext {
    enum Mode { case processed, proRAW }
    enum Purpose {
        case normal(captureID: String, baseZIPError: String?)
        case calibration(index: Int)
    }
    let folderName: String
    let purpose: Purpose
    var requestID: Int64
    var requestedAt: Date
    let requestedDimensions: CMVideoDimensions
    var mode: Mode = .processed
    var orientationLock: OrientationLock = .auto
    var captureRotationAngle: Double? = nil
    var photo: AVCapturePhoto?
    var processingError: Error?
    var zoomFactorAtRequest: Double? = nil
    var lensPositionAtRequest: Float? = nil
    var retryCount = 0
}

// Wide-camera capture and return to the LiDAR session. Called on the capture queue.
extension RGBDRecorder {
    private func preferredHighResolutionDimensions(_ supported: [CMVideoDimensions]) -> CMVideoDimensions? {
        supported.filter { (CaptureResolution.minimum48MPPixels...55_000_000).contains(Int($0.width) * Int($0.height)) }
            .min { abs(Int($0.width) * Int($0.height) - 48_000_000) <
                   abs(Int($1.width) * Int($1.height) - 48_000_000) }
    }

    func highResolutionCamera() -> AVCaptureDevice? {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else { return nil }
        return camera.formats.contains {
            preferredHighResolutionDimensions($0.supportedMaxPhotoDimensions) != nil
        } ? camera : nil
    }

    func startHighResolutionCapture(for capture: CaptureContext, baseZIPError: String?) {
        show("12MP＋Depth撮影済み。48MPを追加撮影中…完了まで端末を動かさないでください")
        session.stopRunning()
        do {
            let dimensions = try configureHighResolutionSession()
            let proRAW = highResolutionOutput?.isAppleProRAWEnabled == true &&
                highResolutionOutput?.availableRawPhotoPixelFormatTypes.contains(where: {
                    AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
                }) == true
            highResolutionContext = HighResolutionContext(folderName: capture.folderName,
                                                          purpose: .normal(captureID: capture.id,
                                                                           baseZIPError: baseZIPError),
                                                          requestID: 0, requestedAt: Date(),
                                                          requestedDimensions: dimensions,
                                                          mode: proRAW ? .proRAW : .processed,
                                                          orientationLock: capture.orientationLock)
            // The newly started wide-camera pipeline can initially deliver a 12MP RAW frame.
            // Allow it to settle before preparing and requesting the 48MP photo.
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, let current = self.highResolutionContext,
                      case .normal(let captureID, _) = current.purpose,
                      captureID == capture.id,
                      self.highResolutionSession?.isRunning == true else { return }
                do { try self.prepareHighResolutionPhoto() }
                catch { self.finishHighResolutionWithError("48MP撮影失敗: \(error.localizedDescription)") }
            }
        } catch {
            recoverFromHighResolution("48MP追加撮影失敗: \(error.localizedDescription)。12MP＋Depthは保存済み: \(capture.folderName)" +
                                      zipFailureSuffix(baseZIPError))
        }
    }

    func configureHighResolutionSession() throws -> CMVideoDimensions {
        guard let camera = highResolutionCamera() else {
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
        // Keep the photo preset: setting activeFormat would switch to inputPriority
        // and has yielded a 12MP photo on the tested device.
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

    func prepareHighResolutionPhoto() throws {
        guard let highOutput = highResolutionOutput, let camera = highResolutionDevice(),
              var context = highResolutionContext else {
            throw RecorderError.message("48MP撮影セッションがありません")
        }
        let connection = highOutput.connection(with: .video)!
        let angle = context.orientationLock.fixedAngle ??
            AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil)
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
        context.captureRotationAngle = Double(angle)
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

    func highResolutionDevice() -> AVCaptureDevice? {
        (highResolutionSession?.inputs.first as? AVCaptureDeviceInput)?.device
    }

    func finishHighResolutionCapture(resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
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
                if Int(dimensions.width) * Int(dimensions.height) < CaptureResolution.minimum48MPPixels,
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
                guard Int(dimensions.width) * Int(dimensions.height) >= CaptureResolution.minimum48MPPixels else {
                    throw RecorderError.message("ProRAWの実解像度が\(dimensions.width)×\(dimensions.height)です")
                }
            }
            let hostTime = hostSeconds(photo.timestamp, session: highResolutionSession)
            if case .calibration(let index) = context.purpose {
                try store.saveCalibration48(photo, proRAW: context.mode == .proRAW,
                                               folderName: context.folderName,
                                               index: index,
                                               requestedAt: context.requestedAt,
                                               capturedHostTime: hostTime,
                                               zoomFactor: context.zoomFactorAtRequest,
                                               lensPosition: context.lensPositionAtRequest)
                highResolutionContext = nil
                calibrationCaptureCount = index
                finish("較正用48MP撮影済み: \(index)枚。通常撮影に戻るとZIPを作成します")
                return
            }
            guard case .normal(let captureID, _) = context.purpose else { return }
            if context.mode == .proRAW {
                try store.appendHighResolution(rawPhoto: photo, captureID: captureID,
                                               folderName: context.folderName,
                                               requestedAt: context.requestedAt,
                                               capturedHostTime: hostTime,
                                               gravity: highResolutionGravity(atHostTime: hostTime),
                                               orientationLock: context.orientationLock,
                                               captureRotationAngle: context.captureRotationAngle,
                                               zoomFactor: context.zoomFactorAtRequest,
                                               lensPosition: context.lensPositionAtRequest)
            } else {
                try store.appendHighResolution(photo: photo, captureID: captureID,
                                               folderName: context.folderName,
                                               requestedAt: context.requestedAt,
                                               capturedHostTime: hostTime,
                                               gravity: highResolutionGravity(atHostTime: hostTime),
                                               orientationLock: context.orientationLock,
                                               captureRotationAngle: context.captureRotationAngle,
                                               zoomFactor: context.zoomFactorAtRequest,
                                               lensPosition: context.lensPositionAtRequest)
            }
            let method = context.mode == .proRAW ? "（ProRAWからRGB生成）" : ""
            recoverFromHighResolution("48MP追加撮影・保存完了\(method): \(context.folderName)")
        } catch {
            let requested = context.requestedDimensions
            finishHighResolutionWithError("48MP撮影失敗: \(error.localizedDescription)。要求\(requested.width)×\(requested.height)")
        }
    }

    func finishHighResolutionWithError(_ message: String) {
        guard let context = highResolutionContext else { recoverFromHighResolution(message); return }
        switch context.purpose {
        case .calibration:
            highResolutionContext = nil
            finish(message)
        case .normal(_, let baseZIPError):
            recoverFromHighResolution("\(message)。12MP＋Depthは保存済み: \(context.folderName)" +
                                      zipFailureSuffix(baseZIPError))
        }
    }

    func recoverFromHighResolution(_ message: String) {
        var result = message
        if let folder = pendingBaseZIPFolder {
            pendingBaseZIPFolder = nil
            do { try store.finishFollowupCapture(folderName: folder) }
            catch { result += "。ZIP作成失敗: \(error.localizedDescription)。再起動するとこの撮影分は破棄されます" }
            let pending = store.folderNeedingZIP()
            DispatchQueue.main.async { self.zipRetryFolder = pending }
        }
        highResolutionSession?.stopRunning()
        highResolutionSession = nil
        highResolutionOutput = nil
        highResolutionContext = nil
        DispatchQueue.main.async { self.ready = false; self.status = "LiDARプレビューを再開中" }
        session.startRunning()
        queue.asyncAfter(deadline: .now() + 2) {
            let running = self.session.isRunning
            DispatchQueue.main.async { self.ready = running }
            self.finish(running ? result : "\(result)。LiDARプレビューの再開に失敗しました")
        }
    }

    private func highResolutionGravity(atHostTime time: TimeInterval?) -> [String: Any] {
        motion.gravityRecord(atHostTime: time)
    }

}

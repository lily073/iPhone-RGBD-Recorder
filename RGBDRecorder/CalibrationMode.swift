import Foundation
import AVFoundation

// Calibration session lifecycle and archive retry. Called on the capture queue after UI entry.
extension RGBDRecorder {
    func startCalibration(resolution: Int) {
        switch resolution {
        case 12: startCalibration12()
        case 48: startCalibration48()
        default: break
        }
    }

    private func startCalibration12() {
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

    private func startCalibration48() {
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
                guard let highSession = self.highResolutionSession,
                      let highCamera = self.highResolutionDevice() else {
                    throw RecorderError.message("48MP撮影セッションがありません")
                }
                DispatchQueue.main.async {
                    self.calibrationPreviewSession = highSession
                    self.calibrationPreviewCamera = highCamera
                    self.showingDepth = false
                    self.previewGeneration += 1
                    self.depthQueue.async { self.depthPreviewEnabled = false }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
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
        let lock = orientationLock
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
            self.highResolutionContext = HighResolutionContext(folderName: folder,
                                                               purpose: .calibration(index: self.calibrationCaptureCount + 1),
                                                               requestID: 0, requestedAt: Date(),
                                                               requestedDimensions: dimensions,
                                                               mode: proRAW ? .proRAW : .processed,
                                                               orientationLock: lock)
            do { try self.prepareHighResolutionPhoto() }
            catch { self.finishHighResolutionWithError("較正用48MP撮影失敗: \(error.localizedDescription)") }
        }
    }

    func stopCalibration() {
        guard calibrationMode, !busy else { return }
        busy = true
        status = "較正用ZIPを作成中"
        if calibrationResolution == 12 {
            queue.async {
                let result = self.finishCalibrationSession()
                self.calibrationFolder = nil
                DispatchQueue.main.async {
                    self.calibrationMode = false
                    self.status = result
                    self.busy = false
                }
            }
            return
        }
        queue.async {
            self.highResolutionSession?.stopRunning()
            self.highResolutionSession = nil
            self.highResolutionOutput = nil
            let result = self.finishCalibrationSession()
            self.calibrationFolder = nil
            DispatchQueue.main.async {
                self.calibrationRotationObservation = nil
                self.calibrationCaptureRotationObservation = nil
                self.calibrationRotationCoordinator = nil
                self.calibrationPreviewSession = nil
                self.calibrationPreviewCamera = nil
                self.calibrationMode = false
                self.ready = false
                self.status = "LiDARプレビューを再開中"
                self.queue.async {
                    self.session.startRunning()
                    self.configurePreviewRotation()
                    self.queue.asyncAfter(deadline: .now() + 2) {
                        let running = self.session.isRunning
                        DispatchQueue.main.async { self.ready = running }
                        self.finish(running ? result : "\(result)。LiDARプレビューの再開に失敗しました")
                    }
                }
            }
        }
    }

    private func finishCalibrationSession() -> String {
        guard let folder = calibrationFolder else { return "較正フォルダがありません" }
        do {
            let saved = try store.finishCalibrationFolder(folderName: folder)
            let next = store.calibrationFolderNeedingZIP()
            DispatchQueue.main.async { self.calibrationZIPRetryFolder = next }
            return saved ? "較正用ZIP作成完了: \(folder)" : "較正用写真がないため撮影フォルダを破棄しました"
        } catch {
            DispatchQueue.main.async { self.calibrationZIPRetryFolder = folder }
            return "較正用ZIP作成失敗: \(error.localizedDescription)。再作成できます"
        }
    }

    func retryCalibrationZIP() {
        guard !busy, let folder = calibrationZIPRetryFolder else { return }
        busy = true
        status = "較正用ZIPを再作成中"
        queue.async {
            do {
                let saved = try self.store.retryCalibrationZIP(folderName: folder)
                let next = self.store.calibrationFolderNeedingZIP()
                DispatchQueue.main.async { self.calibrationZIPRetryFolder = next }
                self.finish(saved ? "較正用ZIP再作成完了: \(folder)" : "較正用写真がないため撮影フォルダを破棄しました")
            } catch {
                self.finish("較正用ZIP再作成失敗: \(error.localizedDescription)")
            }
        }
    }

}

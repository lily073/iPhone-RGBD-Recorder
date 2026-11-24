import AVFoundation
import CoreGraphics

// RGB/Depth preview: layer attachment, rotation, the RGB/Depth toggle and live depth frames.
// Display only; CaptureStore and DepthEncoding own the saved depth format.
extension RGBDRecorder {
    func attachPreview(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        layer.session = calibrationMode && calibrationResolution == 48 ? calibrationPreviewSession : session
        layer.videoGravity = .resizeAspect
        if calibrationMode && calibrationResolution == 48 {
            if let camera = calibrationPreviewCamera {
                let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: layer)
                calibrationRotationCoordinator = coordinator
                calibrationCaptureRotationObservation = coordinator.observe(
                    \.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]
                ) { [weak self] coordinator, _ in
                    let angle = Double(coordinator.videoRotationAngleForHorizonLevelCapture)
                    DispatchQueue.main.async {
                        guard let self, self.calibrationMode, self.calibrationResolution == 48 else { return }
                        self.captureOrientationAngle = angle
                    }
                }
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

    func configurePreviewRotation() {
        guard let camera = captureDevice else { return }
        DispatchQueue.main.async { [self] in
            guard let layer = self.previewLayer else { return }
            self.restoreCaptureOrientationIndicator()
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
}

extension RGBDRecorder: AVCaptureDepthDataOutputDelegate {
    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        guard depthPreviewEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastDepthPreviewTime >= 0.1 else { return }
        lastDepthPreviewTime = now
        guard let image = makeLiveDepthImage(depthData) else { return }
        DispatchQueue.main.async {
            self.receivedDepthPreviewFrame(image)
        }
    }
}

private func makeLiveDepthImage(_ data: AVDepthData) -> CGImage? {
    let depth: AVDepthData
    if data.depthDataType == kCVPixelFormatType_DepthFloat16 {
        depth = data
    } else if data.availableDepthDataTypes.contains(kCVPixelFormatType_DepthFloat16) {
        depth = data.converting(toDepthDataType: kCVPixelFormatType_DepthFloat16)
    } else {
        return nil
    }
    let map = depth.depthDataMap
    let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
    guard width > 0, height > 0,
          CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat16,
          CVPixelBufferGetBytesPerRow(map) >= width * 2,
          CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
    let stride = CVPixelBufferGetBytesPerRow(map)
    // Use robust per-frame limits so nearby surfaces retain visible detail.
    var histogram = [Int](repeating: 0, count: 256)
    var validCount = 0
    for y in 0..<height {
        let row = base.advanced(by: y * stride)
        for x in 0..<width {
            let z = Float(Float16(bitPattern: row.load(fromByteOffset: x * 2, as: UInt16.self)))
            guard z.isFinite, z > 0 else { continue }
            let bin = Int(max(0, min(255, (z - 0.2) * (255 / 7.8))))
            histogram[bin] += 1
            validCount += 1
        }
    }
    func percentile(_ fraction: Double) -> Float {
        let target = Int(Double(validCount) * fraction)
        var seen = 0
        for (bin, count) in histogram.enumerated() {
            seen += count
            if seen >= target { return 0.2 + Float(bin) * (7.8 / 255) }
        }
        return 8
    }
    let low = percentile(0.02), high = percentile(0.98)
    let center = (low + high) / 2
    let span = max(0.5, high - low)
    let near = center - span / 2
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        let row = base.advanced(by: y * stride)
        for x in 0..<width {
            let z = Float(Float16(bitPattern: row.load(fromByteOffset: x * 2, as: UInt16.self)))
            let i = (y * width + x) * 4
            if !z.isFinite || z <= 0 {
                let shade: UInt8 = ((x / 4 + y / 4) % 2 == 0) ? 0 : 255
                pixels[i] = shade; pixels[i + 1] = shade; pixels[i + 2] = shade
            } else {
                let t = max(0, min(1, (z - near) / span))
                let shade = UInt8(235 - 211 * t)
                pixels[i] = shade; pixels[i + 1] = shade; pixels[i + 2] = shade
            }
        }
    }
    let bytes = Data(pixels)
    guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
                    .union(.byteOrder32Little), provider: provider, decode: nil,
                   shouldInterpolate: false, intent: .defaultIntent)
}

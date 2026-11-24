import SwiftUI
import AVFoundation

private struct RGBPreview: UIViewRepresentable {
    let camera: RGBDRecorder

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        camera.attachPreview(view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

private final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

private struct CaptureOrientationBadge: View {
    /// Device-derived capture angle from the rotation coordinator.
    let deviceAngle: Double
    let lock: OrientationLock

    private func quarterTurn(_ angle: Double) -> Int {
        ((Int((angle / 90).rounded()) % 4) + 4) % 4
    }

    private var deviceTurn: Int { quarterTurn(deviceAngle) }
    /// The orientation the next photo is saved in.
    private var savedTurn: Int { quarterTurn(lock.fixedAngle.map(Double.init) ?? deviceAngle) }
    private var isPortrait: Bool { savedTurn % 2 == 1 }

    /// With a fixed lock, holding the phone the opposite way saves the photo upside down.
    private var upsideDown: Bool {
        switch lock {
        case .landscape: deviceTurn == 2
        case .portrait: deviceTurn == 3
        case .auto: false
        }
    }

    private var spokenOrientation: String {
        let saved = isPortrait ? "縦向き" : "横向き"
        let mode = lock == .auto ? "自動" : "固定"
        return upsideDown ? "\(saved)\(mode)。端末が逆向きのため上下逆さまに保存されます" : "\(saved)で保存、\(mode)"
    }

    var body: some View {
        // On the back cameras, capture angle 0 is the native landscape raster (right edge up, Exif 1)
        // and 90 is the upright portrait position of the fixed portrait UI (Exif 6).
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                if lock != .auto { Image(systemName: "lock.fill").font(.caption2) }
                Text(isPortrait ? "縦" : "横").font(.headline.bold())
            }
            if upsideDown { Text("逆さ").font(.caption2.bold()) }
        }
        .rotationEffect(.degrees(90 - Double(deviceTurn * 90)))
        .frame(width: 48, height: 48)
        .background(upsideDown ? .red.opacity(0.8) : .black.opacity(0.65),
                    in: RoundedRectangle(cornerRadius: 8))
        .foregroundStyle(.white)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenOrientation)
        .allowsHitTesting(false)
    }
}

@main struct RGBDRecorderApp: App {
    @StateObject private var camera = RGBDRecorder()
    @State private var includeHighResolution = false
    var body: some Scene {
        WindowGroup {
            GeometryReader { screen in
                VStack(spacing: 0) {
                    Text("iPhone RGBD Recorder")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                    GeometryReader { geometry in
                        ZStack {
                            Color.black
                            RGBPreview(camera: camera)
                                .id(camera.calibrationMode)
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .opacity(camera.showingDepth ? 0 : 1)
                            if camera.showingDepth && !camera.calibrationMode {
                                if let image = camera.depthPreviewImage {
                                    Image(decorative: image, scale: 1)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: geometry.size.width, height: geometry.size.height)
                                } else {
                                    Text(camera.depthPreviewMessage)
                                        .foregroundStyle(.white)
                                        .padding()
                                }
                            }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .overlay(alignment: .topLeading) {
                            Text(camera.calibrationMode ? "\(camera.calibrationResolution)MP較正用プレビュー" :
                                 (camera.showingDepth ? "Depth · 近: 白 / 遠: 黒 / 無効: 市松" : "RGB · タップでDepthへ"))
                                .font(.caption.bold())
                                .padding(8)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                                .foregroundStyle(.white)
                                .padding(8)
                        }
                        .overlay(alignment: .topTrailing) {
                            if camera.ready, let angle = camera.captureOrientationAngle {
                                CaptureOrientationBadge(deviceAngle: angle, lock: camera.orientationLock)
                                    .padding(8)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { if !camera.calibrationMode { camera.togglePreview() } }
                        .accessibilityLabel(camera.showingDepth ? "Depthプレビュー。タップでRGBへ" : "RGBプレビュー。タップでDepthへ")
                    }
                    if !camera.status.isEmpty {
                        Text(camera.status)
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                    }
                    if camera.calibrationMode {
                        Text("通常撮影に戻る前にアプリが終了すると、この較正写真は破棄されます")
                            .font(.caption)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
                    Toggle("48MP高解像度RGB追加撮影", isOn: $includeHighResolution)
                        .font(.footnote)
                        .tint(.yellow)
                        .disabled(!camera.highResolutionAvailable || camera.busy || camera.calibrationMode)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 5)
                    if camera.zipRetryFolder != nil {
                        Button("ZIPを再作成") { camera.retryZIP() }
                            .font(.footnote)
                            .disabled(camera.busy || camera.calibrationMode)
                    }
                    if camera.calibrationZIPRetryFolder != nil {
                        Button("較正用ZIPを再作成") { camera.retryCalibrationZIP() }
                            .font(.footnote)
                            .disabled(camera.busy || camera.calibrationMode)
                    }
                    ZStack {
                        Button {
                            if camera.calibrationMode && camera.calibrationResolution == 48 {
                                camera.captureCalibration()
                            } else {
                                camera.capture(includeHighResolution: camera.calibrationMode ? false : includeHighResolution)
                            }
                        } label: {
                            Circle()
                                .fill(.white)
                                .frame(width: 64, height: 64)
                                .padding(5)
                                .overlay(Circle().stroke(.white, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(camera.calibrationMode ? "較正用\(camera.calibrationResolution)MP撮影" : "撮影")
                        .disabled(!camera.ready || camera.busy)
                        .opacity(camera.ready && !camera.busy ? 1 : 0.4)
                        HStack {
                            Menu {
                                if camera.calibrationMode {
                                    Button("通常撮影に戻る") { camera.stopCalibration() }
                                } else {
                                    Button("12MP較正モード") { camera.startCalibration(resolution: 12) }
                                    if camera.highResolutionAvailable {
                                        Button("48MP較正モード") { camera.startCalibration(resolution: 48) }
                                    }
                                }
                            } label: {
                                Label(camera.calibrationMode ? "\(camera.calibrationResolution)MP較正" : "較正モード", systemImage: "camera.metering.center.weighted")
                                    .font(.footnote)
                                    .padding(8)
                                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .disabled(!camera.ready || camera.busy)
                            Spacer()
                            Menu {
                                Picker("保存する向き", selection: $camera.orientationLock) {
                                    ForEach(OrientationLock.allCases, id: \.self) { Text($0.label).tag($0) }
                                }
                            } label: {
                                Label(camera.orientationLock.label,
                                      systemImage: camera.orientationLock == .auto ? "lock.open.rotation" : "lock.rotation")
                                    .font(.footnote)
                                    .padding(8)
                                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .disabled(camera.busy)
                            .accessibilityLabel("保存する向き: \(camera.orientationLock.label)")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                }
                .frame(width: screen.size.width, height: screen.size.height)
                .foregroundStyle(.white)
                .background(.black)
                .task { camera.start() }
            }
            .background(.black)
        }
    }
}

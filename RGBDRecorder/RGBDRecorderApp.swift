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
    let captureAngle: Double

    private var quarterTurn: Int {
        ((Int((captureAngle / 90).rounded()) % 4) + 4) % 4
    }

    private var isPortrait: Bool { quarterTurn % 2 == 1 }

    private var spokenOrientation: String {
        switch quarterTurn {
        case 0: "横向き、端末の右側が上"
        case 1: "縦向き"
        case 2: "横向き、端末の左側が上"
        default: "逆さ縦向き"
        }
    }

    var body: some View {
        // On this back camera, capture angle 0 is the native landscape raster (right edge up).
        // A 90-degree capture angle is the upright portrait position of the fixed portrait UI.
        Text(isPortrait ? "縦" : "横")
            .font(.headline.bold())
            .rotationEffect(.degrees(90 - Double(quarterTurn * 90)))
            .frame(width: 40, height: 40)
            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(.white)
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
                                CaptureOrientationBadge(captureAngle: angle)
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

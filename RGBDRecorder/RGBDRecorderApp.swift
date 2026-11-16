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
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .opacity(camera.showingDepth ? 0 : 1)
                            if camera.showingDepth {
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
                            Text(camera.showingDepth ? "Depth · 近: 白 / 遠: 黒 / 無効: 市松" : "RGB · タップでDepthへ")
                                .font(.caption.bold())
                                .padding(8)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                                .foregroundStyle(.white)
                                .padding(8)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { camera.togglePreview() }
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
                    Toggle("48MP高解像度RGB追加撮影", isOn: $includeHighResolution)
                        .font(.footnote)
                        .tint(.yellow)
                        .disabled(!camera.highResolutionAvailable || camera.busy)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 5)
                    Button { camera.capture(includeHighResolution: includeHighResolution) } label: {
                        Circle()
                            .fill(.white)
                            .frame(width: 64, height: 64)
                            .padding(5)
                            .overlay(Circle().stroke(.white, lineWidth: 2))
                    }
                        .buttonStyle(.plain)
                        .accessibilityLabel("撮影")
                        .disabled(!camera.ready || camera.busy)
                        .opacity(camera.ready && !camera.busy ? 1 : 0.4)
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

import SwiftUI

@main struct RGBDRecorderApp: App {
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
                Text("保存先: Files › このiPhone内 › RGBDRecorder › Captures")
                    .font(.caption).multilineTextAlignment(.center)
                Text("転送用ZIP: RGBDRecorder › Exports")
                    .font(.caption).multilineTextAlignment(.center)
            }
            .padding()
            .task { camera.start() }
        }
    }
}

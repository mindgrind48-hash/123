import SwiftUI
import AVFoundation

@main
struct GShotApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct Preview: UIViewRepresentable {
    let session: AVCaptureSession
    final class V: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeUIView(context: Context) -> V {
        let view = V()
        (view.layer as! AVCaptureVideoPreviewLayer).session = session
        return view
    }
    func updateUIView(_ uiView: V, context: Context) {}
}

struct ContentView: View {
    @StateObject private var camera = Camera()
    @State private var zero = false
    @State private var frames = 6.0

    var body: some View {
        VStack(spacing: 16) {
            Preview(session: camera.session).aspectRatio(3/4, contentMode: .fit)
            Text(camera.status).font(.footnote)
            Picker("Mode", selection: $zero) {
                Text("HDR+").tag(false)
                Text("Zero process").tag(true)
            }.pickerStyle(.segmented)
            if !zero {
                Text("Frames: \(Int(frames))  (low = fast, high = clean)")
                Slider(value: $frames, in: 3...15, step: 1)
            }
            Button {
                Task { await camera.shoot(zero: zero, frames: Int(frames)) }
            } label: {
                Circle().fill(camera.busy ? .gray : .white).frame(width: 72, height: 72)
            }.disabled(camera.busy)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .preferredColorScheme(.dark)
        .task { await camera.start() }
    }
}

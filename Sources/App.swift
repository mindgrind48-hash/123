import AVFoundation
import SwiftUI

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
    @StateObject private var camera = CameraModel()
    @State private var showGallery = false

    var body: some View {
        VStack(spacing: 10) {
            Preview(session: camera.engine.session)
                .aspectRatio(3 / 4, contentMode: .fit)
                .overlay(alignment: .bottom) { lensBar }
            Text(camera.status).font(.footnote).frame(height: 18)
            ScrollView { controls }.frame(minHeight: 170)
            Picker("Mode", selection: $camera.mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(camera.busy)
            shutterRow
        }
        .padding(.horizontal)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .preferredColorScheme(.dark)
        .task { await camera.start() }
        .sheet(isPresented: $showGallery) { GalleryView() }
    }

    private var lensBar: some View {
        HStack {
            ForEach(camera.lenses) { lens in
                Button(lens.label) { camera.select(lens) }
                    .buttonStyle(.borderedProminent)
                    .tint(lens.id == camera.lensID ? .yellow.opacity(0.8) : .black.opacity(0.5))
                    .disabled(camera.busy)
            }
        }
        .padding(8)
    }

    @ViewBuilder private var controls: some View {
        VStack(spacing: 8) {
            if camera.mode == .raw {
                Text("One Bayer RAW frame. No merging, tone mapping or sharpening.")
                    .font(.caption)
            } else {
                if camera.mode == .portrait {
                    Toggle("Night Sight", isOn: $camera.options.night)
                    slider("Blur", value: $camera.options.blur, range: 0.2...1, step: 0.1)
                }
                let night = camera.mode == .night || (camera.mode == .portrait && camera.options.night)
                if night {
                    Toggle("Phone is braced (longer shutter)", isOn: $camera.options.steady)
                } else {
                    Picker("HDR", selection: $camera.options.style) {
                        ForEach(HDRStyle.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                if night || camera.options.style != .quick {
                    slider("Frames \(Int(camera.options.frames))", value: $camera.options.frames,
                           range: 3...15, step: 1)
                }
                Picker("Skin smoothing", selection: $camera.options.skin) {
                    Text("Skin off").tag(0)
                    Text("Light").tag(1)
                    Text("Medium").tag(2)
                    Text("Strong").tag(3)
                }
                .pickerStyle(.segmented)
                Toggle("Enhance detail", isOn: $camera.options.enhance)
            }
        }
        .font(.subheadline)
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        HStack {
            Text(title).frame(width: 90, alignment: .leading)
            Slider(value: value, in: range, step: step)
        }
    }

    private var shutterRow: some View {
        HStack {
            Button { showGallery = true } label: {
                Image(systemName: "photo.on.rectangle").font(.title2).frame(width: 56, height: 56)
            }
            Spacer()
            Button { Task { await camera.shoot() } } label: {
                Circle().fill(camera.busy ? .gray : .white).frame(width: 72, height: 72)
            }
            .disabled(camera.busy)
            Spacer()
            Button { camera.front.toggle() } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera").font(.title2).frame(width: 56, height: 56)
            }
            .disabled(camera.busy)
        }
    }
}

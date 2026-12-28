import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import SwiftUI

struct GalleryView: View {
    @State private var files: [URL] = []

    var body: some View {
        NavigationStack {
            ScrollView {
                if files.isEmpty {
                    Text("Photos you take in GShot appear here.").padding()
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                    ForEach(files, id: \.self) { file in
                        NavigationLink { EditorView(file: file) } label: { Thumbnail(file: file) }
                    }
                }
            }
            .navigationTitle("Gallery")
            .onAppear { files = Library.all() }
        }
    }
}

private struct Thumbnail: View {
    let file: URL
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.2)
            .aspectRatio(1, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .task {
                let url = file
                image = await Task.detached { () -> UIImage? in
                    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                                    kCGImageSourceThumbnailMaxPixelSize: 360]
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                          let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                    else { return nil }
                    return UIImage(cgImage: cg)
                }.value
            }
    }
}

struct Edits: Equatable {
    var skin = 0.0
    var texture = 0.0
    var clarity = 0.0
    var grain = 0.0
    var glow = 0.0
    var warmth = 0.0
    var exposure = 0.0
}

enum Editor {
    static func load(_ file: URL) -> Picture? {
        guard let sdr = CIImage(contentsOf: file, options: [.applyOrientationProperty: true]) else { return nil }
        let hdr = CIImage(contentsOf: file, options: [.applyOrientationProperty: true, .expandToHDR: true])
        return Picture(sdr: sdr, hdr: hdr ?? sdr)
    }

    static func apply(_ edits: Edits, to picture: Picture) -> Picture {
        var result = Effects.smoothSkin(picture, strength: Float(edits.skin))
        result.apply { image in
            let extent = image.extent
            let scale = Float(max(extent.width, extent.height)) / 4000
            var out = image
            if edits.exposure != 0 {
                let f = CIFilter.exposureAdjust()
                f.inputImage = out
                f.ev = Float(edits.exposure)
                out = f.outputImage!
            }
            if edits.warmth != 0 {
                let f = CIFilter.temperatureAndTint()
                f.inputImage = out
                f.neutral = CIVector(x: 6500 + CGFloat(edits.warmth) * 1500, y: 0)
                f.targetNeutral = CIVector(x: 6500, y: 0)
                out = f.outputImage!
            }
            if edits.texture > 0 {
                out = sharpen(out, radius: 3 * scale, amount: Float(edits.texture))
            } else if edits.texture < 0 {
                let soft = CIFilter.gaussianBlur()
                soft.inputImage = out.clampedToExtent()
                soft.radius = 3 * scale
                let mix = CIFilter.dissolveTransition()
                mix.inputImage = out
                mix.targetImage = soft.outputImage!.cropped(to: extent)
                mix.time = Float(-edits.texture)
                out = mix.outputImage!
            }
            if edits.clarity > 0 {
                out = sharpen(out, radius: 45 * scale, amount: Float(edits.clarity) * 0.6)
            }
            if edits.glow > 0 {
                let f = CIFilter.bloom()
                f.inputImage = out.clampedToExtent()
                f.radius = 30 * scale
                f.intensity = Float(edits.glow)
                out = f.outputImage!.cropped(to: extent)
            }
            if edits.grain > 0 {
                out = grain(out.cropped(to: extent), amount: CGFloat(edits.grain), scale: CGFloat(max(scale, 0.3)))
            }
            return out.cropped(to: extent)
        }
        return result
    }

    private static func sharpen(_ image: CIImage, radius: Float, amount: Float) -> CIImage {
        let f = CIFilter.unsharpMask()
        f.inputImage = image.clampedToExtent()
        f.radius = radius
        f.intensity = amount
        return f.outputImage!.cropped(to: image.extent)
    }

    private static func grain(_ image: CIImage, amount: CGFloat, scale: CGFloat) -> CIImage {
        let noise = CIFilter.randomGenerator().outputImage!
            .transformed(by: CGAffineTransform(scaleX: scale * 1.5, y: scale * 1.5))
        let grey = CIFilter.colorMatrix()
        grey.inputImage = noise
        let channel = CIVector(x: amount * 0.35, y: 0, z: 0, w: 0)
        grey.rVector = channel
        grey.gVector = channel
        grey.bVector = channel
        grey.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        // Centred on mid grey, which soft light leaves unchanged.
        let base = 0.214 - amount * 0.175
        grey.biasVector = CIVector(x: base, y: base, z: base, w: 1)
        let blend = CIFilter.softLightBlendMode()
        blend.inputImage = grey.outputImage!.cropped(to: image.extent)
        blend.backgroundImage = image
        return blend.outputImage!
    }

    static func preview(_ edits: Edits, _ picture: Picture) -> UIImage? {
        var small = picture
        let longest = max(picture.sdr.extent.width, picture.sdr.extent.height)
        let factor = min(1, 1400 / longest)
        small.apply { $0.transformed(by: CGAffineTransform(scaleX: factor, y: factor)) }
        small.apply { $0.cropped(to: CGRect(x: 0, y: 0, width: $0.extent.width.rounded(.down),
                                             height: $0.extent.height.rounded(.down))) }
        let result = apply(edits, to: small).sdr
        guard let cg = Pipeline.context.createCGImage(result, from: result.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct EditorView: View {
    let file: URL
    @State private var picture: Picture?
    @State private var shown: UIImage?
    @State private var edits = Edits()
    @State private var status = ""
    @State private var saving = false

    var body: some View {
        VStack {
            if let shown {
                Image(uiImage: shown).resizable().scaledToFit().frame(maxHeight: .infinity)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
            Text(status).font(.footnote)
            ScrollView {
                row("Skin", $edits.skin, 0...1)
                row("Texture", $edits.texture, -1...1)
                row("Clarity", $edits.clarity, 0...1)
                row("Grain", $edits.grain, 0...1)
                row("Glow", $edits.glow, 0...1)
                row("Warmth", $edits.warmth, -1...1)
                row("Exposure", $edits.exposure, -1...1)
            }
            .frame(maxHeight: 220)
        }
        .padding()
        .toolbar {
            Button("Save copy") { Task { await save() } }.disabled(saving || picture == nil)
        }
        .task {
            picture = Editor.load(file)
            await refresh()
        }
        .task(id: edits) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if !Task.isCancelled { await refresh() }
        }
    }

    private func row(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 80, alignment: .leading)
            Slider(value: value, in: range)
        }
    }

    private func refresh() async {
        guard let picture else { return }
        let current = edits
        let image = await Task.detached { Editor.preview(current, picture) }.value
        if current == edits { shown = image }
    }

    private func save() async {
        guard let picture else { return }
        saving = true
        defer { saving = false }
        status = "Saving…"
        let current = edits
        do {
            let data = try await Task.detached { try Pipeline.encode(Editor.apply(current, to: picture)) }.value
            let name = Library.name("heic")
            try Library.keep(data, name: name)
            try await Library.saveToPhotos(data, name: name)
            status = "Saved a new copy to Photos"
        } catch {
            status = error.localizedDescription
        }
    }
}

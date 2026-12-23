import SwiftUI
import AVFoundation
import Photos
import PhotosUI
import CoreImage
import ImageIO
import UniformTypeIdentifiers

@main
struct FrameGrabberApp: App {
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark) }
    }
}

// Copies the picked video, untouched, into temporary storage
struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Movie(url: copy)
        }
    }
}

@MainActor
final class Grabber: ObservableObject {
    @Published var times: [CMTime] = []
    @Published var index = 0
    @Published var preview: UIImage?
    @Published var status = ""
    @Published var busy = false
    private var asset: AVURLAsset?

    func load(_ item: PhotosPickerItem) async {
        busy = true
        defer { busy = false }
        status = "Loading video…"
        do {
            guard let movie = try await item.loadTransferable(type: Movie.self) else {
                status = "Couldn’t open that video."
                return
            }
            let newTimes = try await Self.frameTimes(movie.url)
            if let old = asset { try? FileManager.default.removeItem(at: old.url) }
            asset = AVURLAsset(url: movie.url)
            times = newTimes
            index = 0
            preview = nil
            status = ""
            await showFrame()
        } catch {
            status = error.localizedDescription
        }
    }

    // Reads the real timestamp of every frame, so variable frame rate works too
    nonisolated static func frameTimes(_ url: URL) async throws -> [CMTime] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }
        var result: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            let time = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            if CMSampleBufferGetNumSamples(sample) > 0, time.isValid, time >= .zero {
                result.append(time)
            }
        }
        if let error = reader.error { throw error }
        guard !result.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return result.sorted { $0 < $1 }
    }

    private func generator(_ asset: AVAsset) -> AVAssetImageGenerator {
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.requestedTimeToleranceBefore = .zero
        g.requestedTimeToleranceAfter = .zero
        if #available(iOS 18.0, *) { g.dynamicRangePolicy = .matchSource }
        return g
    }

    func showFrame() async {
        guard let asset, times.indices.contains(index) else { return }
        let g = generator(asset)
        g.maximumSize = CGSize(width: 1400, height: 1400)  // preview only
        if let result = try? await g.image(at: times[index]), !Task.isCancelled {
            preview = UIImage(cgImage: result.image)
        }
    }

    func step(_ amount: Int) {
        index = min(max(index + amount, 0), max(times.count - 1, 0))
        status = ""
    }

    func save() async {
        guard let asset, times.indices.contains(index) else { return }
        let time = times[index]
        busy = true
        defer { busy = false }
        status = "Saving…"
        do {
            guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
                status = "Allow Photos access in Settings, then try again."
                return
            }
            let image = try await generator(asset).image(at: time).image  // full size
            let data: Data
            if image.bitsPerComponent > 8, let space = image.colorSpace {
                // HDR: 10-bit HEIF at maximum quality
                let quality = CIImageRepresentationOption(
                    rawValue: kCGImageDestinationLossyCompressionQuality as String)
                data = try CIContext().heif10Representation(
                    of: CIImage(cgImage: image), colorSpace: space, options: [quality: 1.0])
            } else {
                // SDR: lossless PNG
                let buffer = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(
                    buffer, UTType.png.identifier as CFString, 1, nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                CGImageDestinationAddImage(dest, image, nil)
                guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
                data = buffer as Data
            }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            status = "Saved \(image.width) × \(image.height) to Photos"
        } catch {
            status = error.localizedDescription
        }
    }
}

struct ContentView: View {
    @StateObject private var grabber = Grabber()
    @State private var item: PhotosPickerItem?
    @State private var stepText = "1"
    @FocusState private var typing: Bool

    private var stepSize: Int { max(Int(stepText) ?? 1, 1) }
    private var last: Int { max(grabber.times.count - 1, 0) }

    var body: some View {
        VStack(spacing: 16) {
            PhotosPicker(selection: $item, matching: .videos, preferredItemEncoding: .current) {
                Label("Choose video", systemImage: "film")
            }
            .disabled(grabber.busy)

            ZStack {
                Color.black
                if let image = grabber.preview {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Text("Pick a video to start").foregroundStyle(.secondary)
                }
            }

            if !grabber.times.isEmpty {
                Text("Frame \(grabber.index + 1) of \(grabber.times.count), at \(grabber.times[min(grabber.index, last)].seconds, specifier: "%.3f") s")
                    .monospacedDigit()

                // Slider snaps to multiples of your step size
                Slider(value: Binding(
                    get: { Double(grabber.index) },
                    set: { value in
                        let snapped = Int((value / Double(stepSize)).rounded()) * stepSize
                        grabber.step(snapped - grabber.index)
                    }), in: 0...Double(max(last, 1)))

                HStack {
                    Button { grabber.step(-stepSize) } label: {
                        Image(systemName: "backward.frame.fill").frame(width: 60, height: 36)
                    }
                    .buttonRepeatBehavior(.enabled)

                    Spacer()
                    Text("Step")
                    TextField("1", text: $stepText)
                        .keyboardType(.numberPad)
                        .focused($typing)
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                    Text("frames")
                    Spacer()

                    Button { grabber.step(stepSize) } label: {
                        Image(systemName: "forward.frame.fill").frame(width: 60, height: 36)
                    }
                    .buttonRepeatBehavior(.enabled)
                }
                .buttonStyle(.bordered)

                Button {
                    Task { await grabber.save() }
                } label: {
                    Text("Save frame to Photos").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(grabber.busy)
            }

            Text(grabber.status).font(.footnote).foregroundStyle(.secondary)
        }
        .padding()
        .tint(.yellow)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { typing = false }
            }
        }
        .onChange(of: item) { newItem in
            if let newItem { Task { await grabber.load(newItem) } }
        }
        .task(id: "\(item?.hashValue ?? 0)-\(grabber.index)") {
            await grabber.showFrame()
        }
        .onTapGesture { typing = false }
    }
}

import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showSettings = false

    var body: some View {
        ZStack {
            ARViewContainer(model: model)
                .ignoresSafeArea()

            if model.phase == .selecting || model.phase == .confirming, let image = model.frozenImage {
                FrozenFrameView(image: image) { p in
                    if model.phase == .selecting || model.phase == .confirming { model.select(at: p) }
                }
                .id(ObjectIdentifier(image))
                .ignoresSafeArea()
            }

            VStack(spacing: 12) {
                topBar
                Spacer()
                if model.phase == .confirming || model.phase == .generating, let cut = model.cutoutPreview {
                    cutoutCard(cut)
                }
                bottomControls
            }
            .padding()

            if model.busy {
                ProgressView().controlSize(.large).padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView(store: model.models).environmentObject(model) }
        .alert("Heads up", isPresented: Binding(get: { model.errorMessage != nil },
                                                set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var topBar: some View {
        HStack {
            Label(modelLabel, systemImage: model.models.state == .ready ? "cpu" : "arrow.down.circle")
                .font(.footnote)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .onTapGesture { showSettings = true }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill").padding(10).background(.ultraThinMaterial, in: Circle())
            }
        }
    }

    private var modelLabel: String {
        switch model.models.state {
        case .ready: return "Idol Turbo · on device"
        case .unknown, .missing: return "Model not downloaded"
        case let .downloading(_, f): return String(format: "Downloading model %.0f%%", f * 100)
        case .failed: return "Model download failed"
        }
    }

    private func cutoutCard(_ image: UIImage) -> some View {
        VStack(spacing: 8) {
            Image(uiImage: image)
                .resizable().scaledToFit()
                .id(ObjectIdentifier(image))
                .frame(maxHeight: 180)
                .background(Checkerboard())
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text("Wrong thing? Tap the object again in the photo.").font(.caption2).foregroundStyle(.secondary)
            if let summary = model.sizeSummary, !summary.isEmpty {
                Text(summary).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else {
                Text("Couldn't find the surface under it, so it can't be sized. Move the phone around the table first, then retake.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.phase == .generating {
                HStack {
                    ProgressView()
                    Text("\(model.stage.capitalized)  \(Int(model.elapsed)) s").font(.callout.monospacedDigit())
                }
            }
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var bottomControls: some View {
        switch model.phase {
        case .scanning:
            VStack(spacing: 8) {
                Text("Point at an object, then capture").font(.callout)
                    .padding(8).background(.ultraThinMaterial, in: Capsule())
                Button(action: model.capture) {
                    Circle().fill(.white).frame(width: 74, height: 74)
                        .overlay(Circle().stroke(.black.opacity(0.3), lineWidth: 3).padding(5))
                }
            }
        case .selecting:
            HStack {
                pill("Cancel", "xmark", action: model.reset)
                Spacer()
                Text("Tap the object to cut it out").font(.callout)
                    .padding(8).background(.ultraThinMaterial, in: Capsule())
            }
        case .confirming:
            HStack {
                pill("Retake", "arrow.counterclockwise", action: model.reset)
                Spacer()
                pill("Generate 3D", "cube.transparent.fill", prominent: true, action: model.generate)
            }
        case .generating:
            EmptyView()
        case .placing:
            VStack(spacing: 8) {
                if let info = model.placedInfo {
                    Text(info + (model.lastTiming.map { String(format: " · %.0f s", $0) } ?? ""))
                        .font(.caption).padding(6).background(.ultraThinMaterial, in: Capsule())
                }
                Text("Tap a surface to place it").font(.callout)
                    .padding(8).background(.ultraThinMaterial, in: Capsule())
            }
        case .placed:
            VStack(spacing: 8) {
                HStack {
                    pill("Upright", "rotate.3d", action: model.flipUpAxis)
                    pill("True size", "ruler", action: model.resetScale)
                    Spacer()
                    pill("New", "camera.fill", prominent: true, action: model.newCapture)
                }
            }
        }
    }

    private func pill(_ title: String, _ icon: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.callout.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(prominent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Material.ultraThinMaterial), in: Capsule())
                .foregroundStyle(prominent ? Color.white : Color.primary)
        }
    }
}

/// Shows the captured frame aspect-fit and reports taps as normalized image coordinates.
struct FrozenFrameView: View {
    let image: UIImage
    let onTap: (CGPoint) -> Void

    var body: some View {
        GeometryReader { geo in
            let fitted = fittedRect(imageSize: image.size, in: geo.size)
            ZStack {
                Color.black
                Image(uiImage: image).resizable().scaledToFit()
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                guard fitted.contains(location) else { return }
                onTap(CGPoint(x: (location.x - fitted.minX) / fitted.width,
                              y: (location.y - fitted.minY) / fitted.height))
            }
        }
    }

    private func fittedRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }
}

struct Checkerboard: View {
    var body: some View {
        Canvas { ctx, size in
            let s: CGFloat = 10
            for y in stride(from: 0, to: size.height, by: s) {
                for x in stride(from: 0, to: size.width, by: s) where (Int(x / s) + Int(y / s)) % 2 == 0 {
                    ctx.fill(Path(CGRect(x: x, y: y, width: s, height: s)), with: .color(.gray.opacity(0.35)))
                }
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var store: ModelStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    switch store.state {
                    case .ready:
                        Label("Idol Turbo is on this iPhone", systemImage: "checkmark.circle.fill")
                        Button("Delete model (frees ~2.6 GB)", role: .destructive) { store.delete() }
                    case let .downloading(file, fraction):
                        ProgressView(value: fraction) {
                            Text("Downloading \(file)")
                        } currentValueLabel: {
                            Text(String(format: "%.0f%% of %@", fraction * 100,
                                        ByteCountFormatter.string(fromByteCount: store.totalBytes, countStyle: .file)))
                        }
                        Text("Keep the app open on Wi-Fi.").font(.caption).foregroundStyle(.secondary)
                    case let .failed(message):
                        Text(message).foregroundStyle(.red)
                        Button("Retry download") { Task { await store.download() } }
                    case .missing, .unknown:
                        Button("Download Idol Turbo (~2.6 GB)") { Task { await store.download() } }
                    }
                } header: { Text("3D model") } footer: {
                    Text("Idol Turbo (Speri Labs, Apache-2.0) runs entirely on the phone through mlx-serve's engine. One-time download from Hugging Face.")
                }
                Section("Quality") {
                    Picker("Steps", selection: $model.preset) {
                        Text("Fast (4 steps)").tag("fast")
                        Text("Default (5 steps)").tag("default")
                        Text("High (8 steps)").tag("high")
                    }
                    Picker("Detail", selection: $model.gaussians) {
                        Text("32k splats").tag(32_768)
                        Text("65k splats").tag(65_536)
                        Text("131k splats").tag(131_072)
                        Text("262k splats").tag(262_144)
                    }
                }
                Section {
                    LabeledContent("Up-axis correction", value: "\(Int(model.rotXDeg))°")
                    Button("Reset to 0°") { model.rotXDeg = 0 }
                } footer: {
                    Text("If objects come out lying down or upside-down, tap Upright after placing; the fix is remembered.")
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .onAppear { store.refresh() }
        }
    }
}

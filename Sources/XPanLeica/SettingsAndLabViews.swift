import SwiftUI

// MARK: - Clean Settings Screen (Zero Creator / Zero Updater / Zero QR)

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var settings = AppSettings.shared
    let camera: CameraEngine
    let onOpenFrames: () -> Void
    let onReplayIntro: () -> Void

    @ObservedObject private var library = AuriLibraryStore.shared
    @State private var showHardwareReport = false
    @State private var confirmClearLibrary = false

    var body: some View {
        NavigationStack {
            List {
                // CAPTURE & SAVE
                Section {
                    Picker("Capture Engine", selection: $settings.normalAlgo) {
                        ForEach(NormalAlgo.allCases) { a in
                            Text(a.label).tag(a)
                        }
                    }

                    Picker("Capture Animation", selection: $settings.captureFX) {
                        ForEach(CaptureFXStyle.allCases) { fx in
                            Text(fx.label).tag(fx)
                        }
                    }

                    Toggle("Save RAW (DNG)", isOn: $settings.saveRawDng)
                    Toggle("Keep Full-Frame Original", isOn: $settings.keepOriginal)
                    Toggle("Auto-Apply Frame Watermark", isOn: $settings.autoFrame)
                    Toggle("Show Corner Badge", isOn: $settings.showLunaLogo)

                    Picker("Night Stacking Duration", selection: $settings.nightSeconds) {
                        ForEach(AppSettings.nightDurationSteps, id: \.self) { s in
                            Text("\(s) seconds").tag(s)
                        }
                    }

                    Toggle("Night AI Denoise", isOn: $settings.nightAiDenoise)
                    if settings.nightAiDenoise {
                        HStack {
                            Text("Amount")
                            Slider(value: $settings.nightAiDenoiseAmount, in: 0.1...1.0, step: 0.05)
                                .accessibilityLabel("Night AI Denoise Amount")
                            Text("\(Int((settings.nightAiDenoiseAmount * 100).rounded()))")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    Picker("Long Exposure Mode", selection: $settings.longExpMode) {
                        ForEach(LongExposureMode.allCases) { m in
                            Text(m.fullTitle).tag(m)
                        }
                    }

                    Picker("Long Exposure Duration", selection: $settings.longExpSeconds) {
                        ForEach(AppSettings.longExpDurationSteps, id: \.self) { s in
                            Text(s == 0 ? "Bulb (Manual Stop)" : "\(s) seconds").tag(s)
                        }
                    }
                } header: {
                    Text("CAPTURE & SAVE")
                } footer: {
                    Text(settings.normalAlgo.descriptionText)
                        .font(.caption)
                }

                // AURI LIBRARY
                Section {
                    Toggle("Save Captures to Auri Library", isOn: $settings.saveToAuriLibrary)
                    Toggle(isOn: $settings.keepRawDngInAuriLibrary) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Keep RAW DNG in Auri Library")
                            Text("Saves full DNG alongside the ungraded HEIC master for RAW & Process Zero shots")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!settings.saveToAuriLibrary)
                    Picker("Storage Limit", selection: $settings.auriLibraryCapGB) {
                        ForEach(AppSettings.libraryCapSteps, id: \.self) { gb in
                            Text(gb == 0 ? "Unlimited" : "\(Int(gb)) GB").tag(gb)
                        }
                    }
                    Text("Used: \(library.totalBytes.formatted(.byteCount(style: .file))) · \(library.assets.count) \(library.assets.count == 1 ? "photo" : "photos")")
                        .foregroundStyle(.secondary)
                    Button("Clear Auri Library", role: .destructive) { confirmClearLibrary = true }
                        .disabled(library.assets.isEmpty)
                        .alert("Clear Auri Library?", isPresented: $confirmClearLibrary) {
                            Button("Delete \(library.assets.count) Photos", role: .destructive) { library.clearAll() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Deletes every editable master in Auri, favorites included. Photos already saved to your Photos library stay there.")
                        }
                } header: {
                    Text("AURI LIBRARY")
                } footer: {
                    Text("Keeps ungraded masters so any photo can be re-edited. Over the limit, the oldest photos that are not favorites are removed after the next shot.")
                        .font(.caption)
                }

                // FRAMES & WATERMARKS
                Section("LEICA & XPAN FRAMES") {
                    Button {
                        onOpenFrames()
                    } label: {
                        HStack {
                            Label("Browse 24 Frame Styles", systemImage: "photo.artframe")
                                .foregroundColor(.white)
                            Spacer()
                            Text(settings.frameStyle.displayName)
                                .font(.caption)
                                .foregroundColor(XPanTheme.orange)
                        }
                    }

                    HStack {
                        Text("Device Label")
                        Spacer()
                        TextField(ExifMetadata.readableHardwareModel(), text: $settings.customDeviceName)
                            .multilineTextAlignment(.trailing)
                            .foregroundColor(.gray)
                    }

                    HStack {
                        Text("Custom Tag")
                        Spacer()
                        TextField("Optional subtitle", text: $settings.customSubtitle)
                            .multilineTextAlignment(.trailing)
                            .foregroundColor(.gray)
                    }

                    HStack {
                        Text("Master Lens")
                        Spacer()
                        TextField("SUMMILUX-M 1:1.4/35 ASPH.", text: $settings.masterLensLabel)
                            .multilineTextAlignment(.trailing)
                            .foregroundColor(.gray)
                    }
                }

                // CONTROLS & AUDIO
                Section("CONTROLS & AUDIO") {
                    Picker("Shutter Sound", selection: $settings.shutterSound) {
                        ForEach(ShutterSoundOption.allCases) { s in
                            Text(s.label).tag(s)
                        }
                    }
                    Toggle("Shutter & UI Sounds", isOn: $settings.soundEnabled)
                    Toggle("Focus Lock Sound", isOn: $settings.focusSoundEnabled)
                    Toggle("Respect Silent Switch", isOn: $settings.respectSilentSwitch)
                    Toggle("Volume Button Shutter", isOn: $settings.volumeShutter)
                }

                // VIEWFINDER & TRANSITIONS
                Section("VIEWFINDER & TRANSITIONS") {
                    Toggle("3×3 Composition Grid", isOn: $settings.showGrid)
                    Toggle("Electronic Spirit Level", isOn: $settings.showLevel)
                    Picker("Lens Switch FX", selection: $settings.lensSwitchFX) {
                        ForEach(LensSwitchFX.allCases) { fx in
                            Text(fx.label).tag(fx)
                        }
                    }
                }

                // ONBOARDING & DIAGNOSTICS
                Section("SYSTEM") {
                    Button {
                        onReplayIntro()
                    } label: {
                        Label("Replay Intro Cutscene", systemImage: "play.circle.fill")
                            .foregroundColor(XPanTheme.orange)
                    }

                    DisclosureGroup("Camera & Iro Capabilities", isExpanded: $showHardwareReport) {
                        Text(camera.hardwareReport())
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(.gray)
                            .padding(.vertical, 4)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.055, green: 0.055, blue: 0.065))
            .navigationTitle("Camera Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.bold)
                        .foregroundColor(XPanTheme.orange)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Interactive 24-Style Leica & XPan Frame Picker Sheet

struct FramePickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var settings = AppSettings.shared

    let sampleImage: UIImage?
    let sampleExif: ExifMetadata
    let filterName: String

    @State private var selectedCategory = "All"
    @State private var previewImage: UIImage?

    private let categories = ["All", "Leica", "XPan / Hasselblad", "Film & Instant"]

    private var visibleStyles: [FrameStyle] {
        if selectedCategory == "All" { return FrameStyle.allCases }
        return FrameStyle.allCases.filter { $0 == .none || $0.category == selectedCategory }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // Live Framed Preview
                ZStack {
                    Color(white: 0.08)
                    if let img = previewImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .padding(12)
                    } else {
                        ProgressView().tint(XPanTheme.orange)
                    }
                }
                .frame(height: 250)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 16)

                Toggle("Auto-apply selected frame on capture", isOn: $settings.autoFrame)
                    .font(.system(size: 13.5, weight: .semibold))
                    .tint(XPanTheme.orange)
                    .padding(.horizontal, 18)

                // Category tabs
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories, id: \.self) { cat in
                            let sel = (selectedCategory == cat)
                            Button {
                                selectedCategory = cat
                            } label: {
                                Text(cat)
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(sel ? .black : .white.opacity(0.8))
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 6)
                                    .background(sel ? XPanTheme.orange : Color.white.opacity(0.10))
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }

                // Grid of all 24 frame options
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(visibleStyles) { style in
                            let active = (settings.frameStyle == style)
                            Button {
                                AudioHapticsEngine.shared.playFilterTick()
                                settings.frameStyle = style
                                if style != .none { settings.autoFrame = true }
                                renderPreview()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(style.displayName)
                                            .font(.system(size: 12.5, weight: .bold))
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                        Text(style.category)
                                            .font(.system(size: 10))
                                            .foregroundColor(active ? XPanTheme.orange : .gray)
                                    }
                                    Spacer()
                                    Text(style.shortTag)
                                        .font(.system(size: 9.5, weight: .black, design: .monospaced))
                                        .foregroundColor(active ? .black : .white.opacity(0.75))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(active ? XPanTheme.orange : Color.white.opacity(0.10))
                                        .clipShape(Capsule())
                                }
                                .padding(12)
                                .background(
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(active ? XPanTheme.orange.opacity(0.16) : Color(white: 0.11))
                                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(active ? XPanTheme.orange : Color.white.opacity(0.08), lineWidth: 1.2))
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
            .background(Color(red: 0.055, green: 0.055, blue: 0.065).ignoresSafeArea())
            .navigationTitle("Leica & XPan Frames (24)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.bold)
                        .foregroundColor(XPanTheme.orange)
                }
            }
            .onAppear { renderPreview() }
        }
        .preferredColorScheme(.dark)
    }

    private func renderPreview() {
        let base = sampleImage ?? makeFallbackPreview()
        let style = settings.frameStyle
        let exif = sampleExif
        let dev = settings.customDeviceName
        let sub = settings.customSubtitle
        let lens = settings.masterLensLabel
        DispatchQueue.global(qos: .userInitiated).async {
            let scaled = scaleDown(base, maxEdge: 720)
            let framed = FrameRenderer.shared.applyFrame(
                to: scaled, style: style, exif: exif, filterName: filterName,
                customDeviceName: dev, customSubtitle: sub, masterLensName: lens
            )
            DispatchQueue.main.async { self.previewImage = framed }
        }
    }

    private func scaleDown(_ img: UIImage, maxEdge: CGFloat) -> UIImage {
        let m = max(img.size.width, img.size.height)
        if m <= maxEdge { return img }
        let s = maxEdge / m
        let sz = CGSize(width: (img.size.width * s).rounded(), height: (img.size.height * s).rounded())
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        return UIGraphicsImageRenderer(size: sz, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: sz))
        }
    }

    private func makeFallbackPreview() -> UIImage {
        let sz = CGSize(width: 650, height: 240)
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        return UIGraphicsImageRenderer(size: sz, format: fmt).image { rc in
            UIColor(red: 0.14, green: 0.18, blue: 0.24, alpha: 1).setFill()
            rc.fill(CGRect(origin: .zero, size: sz))
        }
    }
}

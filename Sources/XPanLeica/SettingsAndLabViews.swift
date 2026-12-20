import SwiftUI
import PhotosUI

// MARK: - Clean Settings Screen (Zero Creator / Zero Updater / Zero QR)

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var settings = AppSettings.shared
    let camera: CameraEngine
    let onOpenFrames: () -> Void
    let onReplayIntro: () -> Void

    @State private var showHardwareReport = false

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

// MARK: - Built-in Photo Lab & Capture Review (Re-Grade & Re-Frame Any Photo)

struct PhotoLabView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var catalog = LutCatalog.shared
    @ObservedObject var settings = AppSettings.shared

    let initialImage: UIImage?
    let initialExif: ExifMetadata

    @State private var pickerItem: PhotosPickerItem?
    @State private var sourceImage: UIImage?
    @State private var previewImage: UIImage?
    @State private var exif: ExifMetadata = ExifMetadata()
    @State private var params = RenderParams()
    @State private var activeCat = "All"
    @State private var searchQuery = ""
    @State private var activeTab = 0 // 0=Filters, 1=Palette, 2=Frames, 3=Adjust
    @State private var comparing = false
    @State private var exporting = false
    @State private var alertMsg: String? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Preview Stage
                ZStack {
                    Color.black
                    if let img = (comparing ? sourceImage : previewImage) ?? sourceImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .padding(10)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { _ in comparing = true }
                                    .onEnded { _ in comparing = false }
                            )
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "photo.stack")
                                .font(.system(size: 40))
                                .foregroundColor(XPanTheme.orange)
                            Text("Open a photo to grade with 251 LUTs, Iro & 24 Frames")
                                .font(.system(size: 13))
                                .foregroundColor(.gray)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 30)
                        }
                    }
                    if comparing {
                        VStack {
                            Text("ORIGINAL")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(Color.black.opacity(0.7)).clipShape(Capsule())
                                .padding(.top, 10)
                            Spacer()
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Lab Control Dock
                VStack(spacing: 10) {
                    // Tab bar
                    HStack(spacing: 8) {
                        labTab("Filters", idx: 0)
                        labTab("Palette", idx: 1)
                        labTab("Frames", idx: 2)
                        labTab("Adjust", idx: 3)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)

                    Group {
                        switch activeTab {
                        case 0: labFiltersPanel
                        case 1: labPalettePanel
                        case 2: labFramesPanel
                        default: labAdjustPanel
                        }
                    }
                    .frame(height: 276)
                }
                .background(Color(red: 0.08, green: 0.08, blue: 0.095))
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Auri Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                        .foregroundColor(.white)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    PhotosPicker(selection: $pickerItem, matching: .images, photoLibrary: .shared()) {
                        Text("Photos")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(XPanTheme.orange)
                    }
                    Button {
                        exportLabPhoto()
                    } label: {
                        if exporting {
                            ProgressView().tint(.white)
                        } else {
                            Text("Save")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(XPanTheme.leicaRed)
                                .clipShape(Capsule())
                        }
                    }
                    .disabled(sourceImage == nil || exporting)
                }
            }
            .onAppear {
                sourceImage = initialImage
                exif = initialExif
                params.filterKey = settings.filterKey
                params.filterStrength = settings.filterStrength
                params.leicaStyle = settings.leicaStyle
                params.authenticLighting = settings.authenticLighting
                params.body = settings.body
                params.frameStyle = settings.frameStyle
                params.customDeviceName = settings.customDeviceName
                params.customSubtitle = settings.customSubtitle
                params.masterLensName = settings.masterLensLabel
                schedulePreview()
            }
            .onChange(of: pickerItem) { _, item in
                guard let item = item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let ui = ImagePipeline.shared.decodeUpright(from: data, maxEdge: Int.max) {
                        let ex = ImagePipeline.shared.extractExif(from: data)
                        await MainActor.run {
                            self.sourceImage = ui
                            self.exif = ex
                            self.schedulePreview()
                        }
                    }
                }
            }
            .onChange(of: params) { _, _ in schedulePreview() }
            .alert("Auri Lab", isPresented: Binding(get: { alertMsg != nil }, set: { if !$0 { alertMsg = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(alertMsg ?? "")
            }
        }
        .preferredColorScheme(.dark)
    }

    private func labTab(_ title: String, idx: Int) -> some View {
        Button { activeTab = idx } label: {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(activeTab == idx ? .black : .white.opacity(0.75))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(activeTab == idx ? XPanTheme.orange : Color.white.opacity(0.08))
                .clipShape(Capsule())
        }
    }

    private var labFiltersPanel: some View {
        let sections = catalog.groupedSections(category: activeCat, searchQuery: searchQuery, lutOnly: false)
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundColor(.gray)
                    TextField("Search looks...", text: $searchQuery)
                        .font(.system(size: 12))
                        .foregroundColor(.white)
                    if !searchQuery.isEmpty {
                        Button { searchQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundColor(.gray)
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.white.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 9))

                HStack(spacing: 4) {
                    Slider(value: $params.filterStrength, in: 0...1)
                        .tint(XPanTheme.orange).frame(width: 82)
                    Text("\(Int(params.filterStrength * 100))%")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 30, alignment: .trailing)
                }
            }
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(LutCatalog.categories, id: \.self) { cat in
                        let isFav = (cat == LutCatalog.favoritesCategory)
                        let sel = (activeCat == cat)
                        Button {
                            AudioHapticsEngine.shared.playFilterTick()
                            activeCat = cat
                        } label: {
                            Text(isFav && !catalog.favoriteKeys.isEmpty ? "★ Favorites (\(catalog.favoriteKeys.count))" : cat)
                                .font(.system(size: 11, weight: sel ? .bold : .semibold))
                                .foregroundColor(sel ? .black : (isFav ? XPanTheme.amber : .white.opacity(0.78)))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(sel ? (isFav ? XPanTheme.amber : XPanTheme.orange) : Color.white.opacity(0.08))
                                .clipShape(Capsule())
                        }
                    }
                }
                .padding(.horizontal, 14)
            }

            ScrollView {
                if sections.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: activeCat == LutCatalog.favoritesCategory ? "star" : "magnifyingglass")
                            .font(.system(size: 22))
                            .foregroundColor(XPanTheme.amber.opacity(0.7))
                        Text(activeCat == LutCatalog.favoritesCategory
                             ? "Tap ☆ on any filter to pin it to Favorites."
                             : "No matching filters.")
                            .font(.system(size: 12))
                            .foregroundColor(.gray)
                    }
                    .padding(.vertical, 26)
                } else {
                    LazyVStack(alignment: .leading, spacing: 8, pinnedViews: [.sectionHeaders]) {
                        ForEach(sections) { sec in
                            Section {
                                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                                    ForEach(sec.items) { entry in
                                        let sel = (params.filterKey == entry.key)
                                        let fav = catalog.isFavorite(entry.key)
                                        HStack(spacing: 6) {
                                            Button {
                                                AudioHapticsEngine.shared.playFilterTick()
                                                params.filterKey = entry.key
                                            } label: {
                                                HStack(spacing: 6) {
                                                    RoundedRectangle(cornerRadius: 1.5)
                                                        .fill(entry.isLunaAi ? XPanTheme.introRed : (entry.cat == "Leica" ? XPanTheme.leicaRed : XPanTheme.orange))
                                                        .frame(width: 3, height: 18)
                                                    Text(entry.name)
                                                        .font(.system(size: 11.5, weight: sel ? .bold : .medium))
                                                        .foregroundColor(.white)
                                                        .lineLimit(1)
                                                    Spacer(minLength: 0)
                                                }
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)

                                            Button {
                                                AudioHapticsEngine.shared.hapticSelection()
                                                withAnimation(.easeInOut(duration: 0.2)) {
                                                    catalog.toggleFavorite(entry.key)
                                                }
                                            } label: {
                                                Image(systemName: fav ? "star.fill" : "star")
                                                    .font(.system(size: 12.5))
                                                    .foregroundColor(fav ? XPanTheme.amber : .white.opacity(0.32))
                                                    .frame(width: 24, height: 24)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        .padding(.leading, 8).padding(.trailing, 4).padding(.vertical, 6)
                                        .background(sel ? XPanTheme.orange.opacity(0.24) : Color.white.opacity(0.06))
                                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(sel ? XPanTheme.orange : .clear, lineWidth: 1))
                                        .clipShape(RoundedRectangle(cornerRadius: 9))
                                    }
                                }
                            } header: {
                                HStack {
                                    Text(sec.title)
                                        .font(.system(size: 10, weight: .black))
                                        .tracking(1.3)
                                        .foregroundColor(sec.isFavorites ? XPanTheme.amber : XPanTheme.orange)
                                    Spacer()
                                    Text(sec.subtitle)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.45))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color(red: 0.08, green: 0.08, blue: 0.095).opacity(0.96))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                }
            }
        }
    }

    private var labPalettePanel: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                ForEach(LeicaGlobalStyle.allCases) { st in
                    Button { params.leicaStyle = st } label: {
                        Text(st.label)
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(params.leicaStyle == st ? .white : .gray)
                            .frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(params.leicaStyle == st ? XPanTheme.leicaRed : Color.white.opacity(0.08))
                            .clipShape(Capsule())
                    }
                }
            }
            .padding(.horizontal, 14)

            PalettePad2D(palette: $params.palette, accentColor: XPanTheme.orange)
                .frame(height: 150)
                .padding(.horizontal, 14)
        }
    }

    private var labFramesPanel: some View {
        let frameGroups: [(String, [FrameStyle])] = [
            ("NO FRAME", [.none]),
            ("LEICA FRAMES", FrameStyle.allCases.filter { $0.category == "Leica" }),
            ("XPAN & HASSELBLAD", FrameStyle.allCases.filter { $0.category == "XPan / Hasselblad" }),
            ("FILM & INSTANT", FrameStyle.allCases.filter { $0.category == "Film & Instant" })
        ]
        return VStack(spacing: 8) {
            // Crop aspect pills
            HStack(spacing: 6) {
                ForEach(CaptureBody.allCases) { b in
                    Button { params.body = b } label: {
                        Text(b.badgeLabel)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(params.body == b ? .black : .white)
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                            .background(params.body == b ? XPanTheme.orange : Color.white.opacity(0.08))
                            .clipShape(Capsule())
                    }
                }
            }
            .padding(.horizontal, 14)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8, pinnedViews: [.sectionHeaders]) {
                    ForEach(frameGroups, id: \.0) { groupTitle, styles in
                        Section {
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                                ForEach(styles) { st in
                                    let sel = (params.frameStyle == st)
                                    Button {
                                        AudioHapticsEngine.shared.playFilterTick()
                                        params.frameStyle = st
                                    } label: {
                                        HStack {
                                            Text(st.displayName)
                                                .font(.system(size: 11.5, weight: sel ? .bold : .medium))
                                                .foregroundColor(.white).lineLimit(1)
                                            Spacer()
                                            Text(st.shortTag)
                                                .font(.system(size: 9, weight: .black, design: .monospaced))
                                                .foregroundColor(sel ? .black : .white.opacity(0.6))
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .background(sel ? XPanTheme.orange : Color.white.opacity(0.09))
                                                .clipShape(Capsule())
                                        }
                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                        .background(sel ? XPanTheme.orange.opacity(0.26) : Color.white.opacity(0.06))
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(sel ? XPanTheme.orange : .clear, lineWidth: 1))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                }
                            }
                        } header: {
                            Text(groupTitle)
                                .font(.system(size: 10, weight: .black))
                                .tracking(1.3)
                                .foregroundColor(XPanTheme.orange)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(red: 0.08, green: 0.08, blue: 0.095).opacity(0.96))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
    }

    private var labAdjustPanel: some View {
        ScrollView {
            VStack(spacing: 8) {
                labSlider("Contrast", value: $params.adjust.contrast, range: -100...100)
                labSlider("Temp", value: $params.adjust.temperature, range: -100...100)
                labSlider("Tint", value: $params.adjust.tint, range: -100...100)
                labSlider("Saturation", value: $params.adjust.saturation, range: -100...100)
                labSlider("Sharpness", value: $params.adjust.sharpness, range: 0...100)
                labSlider("Vignette", value: $params.adjust.vignetteBoost, range: 0...100)
                labSlider("Grain", value: $params.adjust.grainBoost, range: 0...100)
                labSlider("Halation", value: $params.adjust.halationBoost, range: 0...100)
            }
            .padding(.horizontal, 16)
        }
    }

    private func labSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(label).font(.system(size: 11.5)).foregroundColor(.white.opacity(0.8)).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range).tint(XPanTheme.orange)
            Text(String(format: "%.0f", value.wrappedValue)).font(.system(size: 11, design: .monospaced)).foregroundColor(.white).frame(width: 34, alignment: .trailing)
        }
    }

    private func schedulePreview() {
        guard let src = sourceImage else { return }
        let p = params
        let ex = exif
        DispatchQueue.global(qos: .userInitiated).async {
            // Downscale for responsive preview
            let maxE: CGFloat = 1080
            let m = max(src.size.width, src.size.height)
            let base: UIImage
            if m > maxE {
                let s = maxE / m
                let sz = CGSize(width: (src.size.width * s).rounded(), height: (src.size.height * s).rounded())
                let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
                base = UIGraphicsImageRenderer(size: sz, format: fmt).image { _ in src.draw(in: CGRect(origin: .zero, size: sz)) }
            } else {
                base = src
            }
            let rendered = ImagePipeline.shared.renderFull(image: base, params: p, exif: ex, applyCrop: true, applyFrame: true)
            DispatchQueue.main.async { self.previewImage = rendered }
        }
    }

    private func exportLabPhoto() {
        guard let src = sourceImage else { return }
        exporting = true
        let p = params
        let ex = exif
        Task {
            do {
                let rendered = await Task.detached(priority: .userInitiated) {
                    ImagePipeline.shared.renderFull(image: src, params: p, exif: ex, applyCrop: true, applyFrame: true)
                }.value
                guard let finalImg = rendered else { throw NSError(domain: "XPanLeica", code: 50) }
                let entry = catalog.byKey(p.filterKey)
                _ = try await ImagePipeline.shared.saveToPhotos(image: finalImg, exif: ex, filterName: entry.name)
                await MainActor.run {
                    exporting = false
                    alertMsg = "Saved full-resolution photo to your Photos library with EXIF preserved."
                }
            } catch {
                await MainActor.run {
                    exporting = false
                    alertMsg = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

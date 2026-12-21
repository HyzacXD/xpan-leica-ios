import CoreImage
import SwiftUI

// MARK: - Auri Lab: editor + album in one full-screen cover

struct AuriLabRootView: View {
    /// A capture that is not in the library (library switched off).
    let sessionImage: UIImage?
    let sessionExif: ExifMetadata

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = AuriLibraryStore.shared
    @State private var route: Route?

    private enum Route: Equatable { case library, asset(UUID), session }

    var body: some View {
        Group {
            switch route {
            case .library:
                AuriLibraryView(onOpen: { route = .asset($0) }, onDone: { dismiss() })
            case .asset(let id):
                if let a = store.asset(id) {
                    PhotoLabView(source: .asset(a), onLibrary: { route = .library }, onDone: { dismiss() }).id(id)
                } else {
                    // Deleted or pruned while open
                    Color.black.ignoresSafeArea().onAppear { route = .library }
                }
            case .session:
                if let img = sessionImage {
                    PhotoLabView(source: .session(img, sessionExif), onLibrary: { route = .library }, onDone: { dismiss() })
                }
            case nil:
                ZStack(alignment: .top) {
                    Color.black.ignoresSafeArea()
                    ProgressView("Finishing your photo…").tint(XPanTheme.orange).foregroundColor(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    BackToCameraButton { dismiss() }.frame(maxWidth: .infinity)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear(perform: pickStart)
        .onChange(of: store.isLoaded) { _, _ in pickStart() }
        .onChange(of: store.pendingSaves) { _, _ in pickStart() }
    }

    /// Opens on the latest photo, waiting for one that is still being written so the thumbnail never leads to an older shot.
    private func pickStart() {
        guard route == nil else { return }
        if sessionImage != nil { route = .session; return }
        guard store.isLoaded, store.pendingSaves == 0 else { return }
        route = store.assets.first.map { .asset($0.id) } ?? .library
    }
}

/// Small arrow at the very top of the editor.
private struct BackToCameraButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.compact.down")
                .font(.system(size: 26, weight: .semibold))
                .foregroundColor(.white.opacity(0.8))
                .frame(width: 72, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Back to camera")
    }
}

// MARK: - Preview renderer (latest request wins)

private final class LabPreviewRenderer: ObservableObject, @unchecked Sendable {
    struct Request {
        var params: RenderParams
        var exif: ExifMetadata
        var framed: Bool
    }

    @Published private(set) var image: UIImage?
    @Published private(set) var before: UIImage?
    @Published private(set) var failed = false

    private let queue = DispatchQueue(label: "com.xpanleica.lab.preview", qos: .userInitiated)
    private let lock = NSLock()
    private var latest = 0
    private var base: UIImage?          // only touched on `queue`
    private var beforeBody: CaptureBody? // only touched on `queue`

    func load(_ make: @escaping @Sendable () -> UIImage?) {
        queue.async { [self] in
            base = autoreleasepool { make() }
            if base == nil { DispatchQueue.main.async { self.failed = true } }
        }
    }

    /// Always renders, even when newer previews are waiting: the album must show the final edit.
    func renderThumb(_ r: Request, done: @escaping @Sendable (UIImage) -> Void) {
        queue.async { [self] in
            guard let base else { return }
            autoreleasepool {
                if let out = ImagePipeline.shared.renderFull(image: base, params: r.params, exif: r.exif, applyCrop: true, applyFrame: r.framed) { done(out) }
            }
        }
    }

    func render(_ r: Request) {
        let token = lock.withLock { latest += 1; return latest }
        queue.async { [self] in
            guard lock.withLock({ token == latest }), let base else { return }
            autoreleasepool {
                if beforeBody != r.params.body {
                    beforeBody = r.params.body
                    var plain = RenderParams()
                    plain.body = r.params.body
                    let img = ImagePipeline.shared.renderFull(image: base, params: plain, exif: r.exif, applyCrop: true, applyFrame: false)
                    DispatchQueue.main.async { self.before = img }
                }
                let out = ImagePipeline.shared.renderFull(image: base, params: r.params, exif: r.exif, applyCrop: true, applyFrame: r.framed)
                DispatchQueue.main.async { self.image = out }
            }
        }
    }
}

// MARK: - Non-destructive editor

struct PhotoLabView: View {
    enum Source {
        case asset(AuriAsset)
        case session(UIImage, ExifMetadata)
    }

    private enum Tab: String, CaseIterable, Identifiable {
        case looks = "Looks", light = "Light", adjust = "Adjust", aperture = "Aperture", frame = "Crop"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .looks: return "camera.filters"
            case .light: return "sun.max"
            case .adjust: return "slider.horizontal.3"
            case .aperture: return "camera.aperture"
            case .frame: return "crop"
            }
        }
    }

    let source: Source
    let onLibrary: () -> Void
    let onDone: () -> Void

    @ObservedObject private var catalog = LutCatalog.shared
    @ObservedObject private var aperture = ApertureSettings.shared
    @StateObject private var preview = LabPreviewRenderer()
    @Environment(\.scenePhase) private var scenePhase

    @State private var params = RenderParams()
    @State private var savedParams: RenderParams?
    @State private var saveWork: DispatchWorkItem?
    @State private var thumbOutdated = false
    @State private var tab = Tab.looks
    @State private var activeCat = "All"
    @State private var searchQuery = ""
    @GestureState private var comparing = false
    @State private var lastCompare = Date.distantPast
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.3, dampingFraction: 0.85))) private var pull: CGFloat = 0
    @State private var leavingAt: CGFloat = 0 // keeps the page where the finger let go while the cover closes
    @State private var showInfo = false
    @State private var exporting = false
    @State private var alertMsg: String?
    @State private var namingRecipe = false
    @State private var recipeName = ""

    private var asset: AuriAsset? { if case .asset(let a) = source { return a }; return nil }
    private var exif: ExifMetadata {
        switch source {
        case .asset(let a): return a.exif.metadata()
        case .session(_, let e): return e
        }
    }
    private var pixelSize: CGSize {
        switch source {
        case .asset(let a): return CGSize(width: a.pixelWidth, height: a.pixelHeight)
        case .session(let img, _): return img.size
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                stage
                VStack(spacing: 10) {
                    HStack(spacing: 6) { ForEach(Tab.allCases) { tabButton($0) } }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                    Group {
                        switch tab {
                        case .looks: labFiltersPanel
                        case .light: lightPanel
                        case .adjust: adjustPanel
                        case .aperture: aperturePanel
                        case .frame: labFramesPanel
                        }
                    }
                    .frame(height: 290)
                }
                .background(Color(red: 0.08, green: 0.08, blue: 0.095))
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Auri Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .sheet(isPresented: $showInfo) { AuriInfoSheet(asset: asset, exif: exif, pixelSize: pixelSize) }
            .alert("Auri Lab", isPresented: Binding(get: { alertMsg != nil }, set: { if !$0 { alertMsg = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(alertMsg ?? "")
            }
            .alert("Save Recipe", isPresented: $namingRecipe) {
                TextField("Recipe name", text: $recipeName)
                Button("Save") { saveRecipe() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Saves the look, strength, Leica style, palette and color adjustments as a reusable filter.")
            }
        }
        .offset(y: max(pull, leavingAt))
        .background(Color.black.ignoresSafeArea())
        .accessibilityAction(.escape, backToCamera)
        .preferredColorScheme(.dark)
        .onAppear(perform: open)
        .onDisappear { saveEverything() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { saveEverything() } }
        .onChange(of: params) { _, _ in
            renderPreview()
            scheduleSave()
        }
        .onChange(of: tab) { old, new in if old == .aperture || new == .aperture { renderPreview() } }
        .onChange(of: comparing) { _, on in lastCompare = on ? .distantFuture : Date() }
    }

    // MARK: Picture

    private var stage: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let img = comparing ? (preview.before ?? preview.image) : preview.image {
                    let size = Self.fit(img.size, in: CGSize(width: geo.size.width - 20, height: geo.size.height - 20))
                    Image(uiImage: img)
                        .resizable()
                        .frame(width: size.width, height: size.height)
                        .overlay {
                            if tab == .aperture, !comparing, let f = params.aperture.uprightFocus {
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(XPanTheme.amber, lineWidth: 1.5)
                                    .frame(width: 54, height: 54)
                                    .position(x: f.x * size.width, y: f.y * size.height)
                                    .allowsHitTesting(false)
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(LongPressGesture(minimumDuration: 0.18).sequenced(before: DragGesture(minimumDistance: 0))
                            .updating($comparing) { value, state, _ in if case .second(true, _) = value { state = true } })
                        .simultaneousGesture(SpatialTapGesture().onEnded { tap in setFocus(tap.location, in: size) })
                        .accessibilityLabel("Photo preview")
                        .accessibilityHint("Touch and hold to compare with the ungraded picture")
                } else if preview.failed {
                    Text("This photo could not be opened.").font(.system(size: 13)).foregroundColor(.gray)
                } else {
                    ProgressView().tint(XPanTheme.orange)
                }
                if comparing {
                    Text("BEFORE (Ungraded)")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Color.black.opacity(0.7)).clipShape(Capsule())
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, 10)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(swipeDown)
        }
    }

    /// Pull the picture down to go back to the camera. Global coordinates, because the page moves with the finger.
    private var swipeDown: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .updating($pull) { value, state, _ in
                state = canSwipe(value) ? value.translation.height : 0
            }
            .onEnded { value in
                guard canSwipe(value), value.translation.height > 120 || value.predictedEndTranslation.height > 320 else { return }
                leavingAt = value.translation.height
                backToCamera()
            }
    }

    /// Downwards only, and never while (or right after) holding the picture to compare.
    private func canSwipe(_ v: DragGesture.Value) -> Bool {
        !comparing && Date().timeIntervalSince(lastCompare) > 0.3 && v.translation.height > abs(v.translation.width) * 1.3
    }

    private func backToCamera() {
        flushEdits()
        onDone()
    }

    private static func fit(_ s: CGSize, in box: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return .zero }
        let k = max(0, min(box.width / s.width, box.height / s.height))
        return CGSize(width: s.width * k, height: s.height * k)
    }

    /// The Aperture tab shows the picture without its frame, so a tap maps straight onto the photo.
    private func setFocus(_ pt: CGPoint, in size: CGSize) {
        guard tab == .aperture, !comparing, Date().timeIntervalSince(lastCompare) > 0.3, size.width > 1, size.height > 1 else { return }
        AudioHapticsEngine.shared.hapticLight()
        var a = params.aperture
        a.orientation = 0
        a.focusX = max(0, min(1, pt.x / size.width))
        a.focusY = max(0, min(1, pt.y / size.height))
        a.enabled = true
        params.aperture = a
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) { BackToCameraButton(action: backToCamera) }
        ToolbarItem(placement: .topBarLeading) {
            Button {
                flushEdits()
                onLibrary()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                    Text("Library")
                }
                .font(.system(size: 14, weight: .semibold))
            }
            .foregroundColor(XPanTheme.orange)
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                if let a = asset {
                    Button { AuriLibraryStore.shared.toggleFavorite(id: a.id) } label: {
                        Label(a.isFavorite ? "Remove Favorite" : "Favorite", systemImage: a.isFavorite ? "star.slash" : "star")
                    }
                }
                Button { showInfo = true } label: { Label("Info", systemImage: "info.circle") }
                Button {
                    recipeName = "\(catalog.byKey(params.filterKey).name) Recipe"
                    namingRecipe = true
                } label: { Label("Save Recipe…", systemImage: "wand.and.stars") }
                Section("Reset") {
                    if let a = asset {
                        Button { params = a.initialRecipe.renderParams } label: { Label("Reset to As-Shot", systemImage: "arrow.uturn.backward") }
                    }
                    Button(action: resetToUngraded) { Label("Reset to Ungraded Original", systemImage: "circle.slash") }
                }
            } label: {
                Image(systemName: "ellipsis.circle").foregroundColor(.white)
            }
            .accessibilityLabel("More")
            if exporting {
                ProgressView().tint(.white)
            } else if let a = asset, a.hasDng {
                Menu {
                    Button { export(fromDng: false) } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
                    Button { export(fromDng: true) } label: { Label("Develop RAW & Save", systemImage: "camera.aperture") }
                    Button(action: exportDng) { Label("Export DNG", systemImage: "doc") }
                } label: { saveLabel }
            } else {
                Button { export(fromDng: false) } label: { saveLabel }
                    .disabled(preview.image == nil)
            }
        }
    }

    private var saveLabel: some View {
        Text("Save")
            .font(.system(size: 13, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(XPanTheme.leicaRed)
            .clipShape(Capsule())
    }

    private func tabButton(_ t: Tab) -> some View {
        Button { tab = t } label: {
            VStack(spacing: 2) {
                Image(systemName: t.icon).font(.system(size: 13, weight: .semibold))
                Text(t.rawValue).font(.system(size: 10.5, weight: .bold)).lineLimit(1)
            }
            .foregroundColor(tab == t ? .black : .white.opacity(0.75))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(tab == t ? XPanTheme.orange : Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 11))
        }
        .accessibilityAddTraits(tab == t ? .isSelected : [])
    }

    // MARK: Panels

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

    private var lightPanel: some View {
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
            Toggle("Authentic Lighting", isOn: $params.authenticLighting)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white)
                .tint(XPanTheme.orange)
            PalettePad2D(palette: $params.palette, accentColor: XPanTheme.orange)
                .frame(height: 165)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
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
                    Button { setBody(b) } label: {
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

            Toggle("Corner badge", isOn: $params.showLunaBadge)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
                .tint(XPanTheme.orange)
                .padding(.horizontal, 16)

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

    private var adjustPanel: some View {
        ScrollView {
            VStack(spacing: 8) {
                labSlider("Exposure", value: $params.exposureEV, range: -2...2, format: "%+.1f")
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

    private var aperturePanel: some View {
        ScrollView {
            VStack(spacing: 8) {
                Text(params.aperture.uprightFocus == nil ? "Tap the photo to choose what stays sharp" : "Tap the photo to move the focus")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.6))
                ApertureControlsView(p: $params.aperture, depthState: aperture.depthState)
            }
            .padding(.bottom, 12)
        }
    }

    private func labSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, format: String = "%.0f") -> some View {
        HStack {
            Text(label).font(.system(size: 11.5)).foregroundColor(.white.opacity(0.8)).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range).tint(XPanTheme.orange).accessibilityLabel(label)
            Text(String(format: format, value.wrappedValue)).font(.system(size: 11, design: .monospaced)).foregroundColor(.white).frame(width: 38, alignment: .trailing)
        }
    }

    // MARK: Editing

    private func open() {
        guard savedParams == nil else { return }
        let edge = 1080
        switch source {
        case .asset(let a):
            params = a.recipe.renderParams
            preview.load { AuriLibraryStore.shared.loadMasterImage(for: a, maxEdge: edge) }
        case .session(let img, _):
            let s = AppSettings.shared
            params.filterKey = s.filterKey
            params.filterStrength = s.filterStrength
            params.leicaStyle = s.leicaStyle
            params.authenticLighting = s.authenticLighting
            params.body = s.body
            params.frameStyle = s.autoFrame ? s.frameStyle : .none
            params.customDeviceName = s.customDeviceName
            params.customSubtitle = s.customSubtitle
            params.masterLensName = s.masterLensLabel
            preview.load {
                let k = min(1, CGFloat(edge) / max(img.size.width, img.size.height, 1))
                let size = CGSize(width: (img.size.width * k).rounded(), height: (img.size.height * k).rounded())
                let f = UIGraphicsImageRendererFormat()
                f.scale = 1
                return UIGraphicsImageRenderer(size: size, format: f).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
            }
        }
        savedParams = params
        renderPreview()
    }

    private func renderPreview() {
        var p = params
        if tab == .aperture { p.showLunaBadge = false }
        preview.render(.init(params: p, exif: exif, framed: tab != .aperture))
    }

    private func setBody(_ b: CaptureBody) {
        guard b != params.body else { return }
        var p = params
        if let f = p.aperture.uprightFocus {
            let moved = AuriLibraryPolicy.remapFocus(x: f.x, y: f.y, width: pixelSize.width, height: pixelSize.height,
                                                     from: Double(p.body.aspectRatio), to: Double(b.aspectRatio))
            p.aperture.orientation = 0
            p.aperture.focusX = moved?.x
            p.aperture.focusY = moved?.y
        }
        p.body = b
        params = p
    }

    private func resetToUngraded() {
        var p = RenderParams()
        // Facts about the shot and label texts are not edits
        p.sceneTier = params.sceneTier; p.exposureSec = params.exposureSec; p.zoomRatio = params.zoomRatio; p.lensAperture = params.lensAperture
        p.body = params.body; p.lunaBadgeText = params.lunaBadgeText
        p.customDeviceName = params.customDeviceName; p.customSubtitle = params.customSubtitle; p.masterLensName = params.masterLensName
        params = p
    }

    private func scheduleSave() {
        guard asset != nil, savedParams != nil else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { flushEdits() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func flushEdits() {
        saveWork?.cancel()
        saveWork = nil
        guard let a = asset, let last = savedParams, last != params else { return }
        savedParams = params
        AuriLibraryStore.shared.updateRecipe(id: a.id, recipe: AuriEditRecipe(params))
        thumbOutdated = true
    }

    /// Leaving the editor: also brings the album thumbnail up to date.
    private func saveEverything() {
        flushEdits()
        guard let a = asset, thumbOutdated else { return }
        thumbOutdated = false
        let recipe = AuriEditRecipe(params)
        preview.renderThumb(.init(params: params, exif: exif, framed: true)) {
            AuriLibraryStore.shared.updateRecipe(id: a.id, recipe: recipe, thumb: $0)
        }
    }

    private func saveRecipe() {
        let name = recipeName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        // A recipe on top of a recipe: store the filter underneath, because presets do not nest
        let base = catalog.byKey(params.filterKey).savedPreset
        catalog.saveUserPreset(SavedPreset(
            id: UUID().uuidString.prefix(8).lowercased(),
            name: name,
            baseFilterKey: base?.baseFilterKey ?? params.filterKey,
            filterStrength: params.filterStrength * (base?.filterStrength ?? 1),
            leicaStyle: params.leicaStyle == .off ? (base?.leicaStyle ?? 0) : params.leicaStyle.rawValue,
            palette: params.palette.isNeutral ? (base?.palette ?? params.palette) : params.palette,
            adjust: params.adjust.isZero ? (base?.adjust ?? params.adjust) : params.adjust
        ))
        alertMsg = "Saved “\(name)” to your filters."
    }

    // MARK: Export

    private func export(fromDng: Bool) {
        flushEdits()
        exporting = true
        let p = params
        let source = source
        Task {
            do {
                switch source {
                case .asset(let a):
                    try await AuriLabExporter.export(a, params: p, fromDng: fromDng)
                case .session(let img, let e):
                    try await AuriLabExporter.save(CIImage(image: img), params: p, exif: e)
                }
                alertMsg = "Saved a full-resolution copy to Photos."
            } catch {
                alertMsg = "Export failed: \(error.localizedDescription)"
            }
            exporting = false
        }
    }

    private func exportDng() {
        guard let a = asset, let url = AuriLibraryStore.shared.dngURL(for: a) else { return }
        exporting = true
        Task {
            do {
                try await ImagePipeline.shared.saveDngToPhotos(url)
                alertMsg = "Saved the DNG to Photos."
            } catch {
                alertMsg = "Export failed: \(error.localizedDescription)"
            }
            exporting = false
        }
    }
}

// MARK: - Full-resolution export

enum AuriLabExporter {
    static func export(_ a: AuriAsset, params: RenderParams, fromDng: Bool = false) async throws {
        let store = AuriLibraryStore.shared
        let exif = store.fullExif(for: a)
        let input: CIImage?
        if fromDng, let url = store.dngURL(for: a), let data = try? Data(contentsOf: url) {
            input = ImagePipeline.shared.developRawDng(data: data, style: .forPhoto(processZero: a.normalAlgo == .processZero, authenticLighting: params.authenticLighting), iso: Float(exif.iso ?? 100))
        } else {
            input = store.loadMasterCI(for: a)
        }
        try await save(input, params: params, exif: exif)
    }

    static func save(_ input: CIImage?, params: RenderParams, exif: ExifMetadata) async throws {
        let rendered = await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                input.flatMap { ImagePipeline.shared.renderFullCI(ciImage: $0, params: params, exif: exif, applyCrop: true, applyFrame: true) }
            }
        }.value
        guard let rendered else {
            throw NSError(domain: "XPanLeica", code: 50, userInfo: [NSLocalizedDescriptionKey: "The photo could not be rendered."])
        }
        _ = try await ImagePipeline.shared.saveToPhotos(image: rendered, exif: exif, filterName: LutCatalog.shared.byKey(params.filterKey).name)
    }
}

// MARK: - Info

private struct AuriInfoSheet: View {
    let asset: AuriAsset?
    let exif: ExifMetadata
    let pixelSize: CGSize
    @Environment(\.dismiss) private var dismiss

    private var rows: [(String, String)] {
        var r: [(String, String)] = [("Camera", exif.deviceLabel)]
        if let l = exif.lensModel { r.append(("Lens", l)) }
        if exif.focal35 != nil { r.append(("Focal length", exif.focalString)) }
        if exif.fNumber != nil { r.append(("Aperture", exif.apertureString)) }
        if exif.exposureTime != nil { r.append(("Shutter", exif.shutterString)) }
        if let i = exif.iso { r.append(("ISO", "\(i)")) }
        r.append(("Resolution", String(format: "%.0f × %.0f (%.1f MP)", pixelSize.width, pixelSize.height, pixelSize.width * pixelSize.height / 1_000_000)))
        if let a = asset {
            r.append(("Taken", a.createdAt.formatted(date: .abbreviated, time: .shortened)))
            r.append(("Mode", a.source == .imported ? "Imported" : a.captureMode.title + (a.normalAlgo == .hardwareIsp ? "" : " · \(a.normalAlgo.label)")))
            r.append((a.hasDng ? "Size (with DNG)" : "Master size", a.fileSizeBytes.formatted(.byteCount(style: .file))))
        }
        return r
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(rows, id: \.0) { LabeledContent($0.0, value: $0.1) }
                if asset?.hasDng == true { Label("RAW DNG kept", systemImage: "checkmark.seal").foregroundColor(XPanTheme.amber) }
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}

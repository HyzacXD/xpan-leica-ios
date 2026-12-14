import SwiftUI

// MARK: - Full Filter Library Submenu (6 Curated Leica Collections + Search + Top 5 Pinning)

struct FilterLibrarySheet: View {
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var catalog = LutCatalog.shared

    let initialCollection: FilterCollection?
    let onImportCube: () -> Void
    let onSaveRecipe: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchQuery = ""
    @State private var path: [FilterCollection] = []

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Color(red: 0.055, green: 0.055, blue: 0.065).ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        // Search bar
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white.opacity(0.45))
                            TextField("Search 251 looks (M9, M3, Kodak, Fuji, GR III...)", text: $searchQuery)
                                .font(.system(size: 13.5))
                                .foregroundColor(.white)
                                .autocorrectionDisabled()
                            if !searchQuery.isEmpty {
                                Button { searchQuery = "" } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 14))
                                        .foregroundColor(.white.opacity(0.45))
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            searchResultsView
                        } else {
                            // 1. Pinned Top 5 Quick-Access Bar Editor
                            top5EditorSection

                            // 2. 6 Curated Photography Collections (2-column sleek Leica cards)
                            collectionsGridSection

                            // 3. Quick Actions (.cube Import + Save Current Recipe)
                            customActionsSection
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("Look Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(Color(red: 0.055, green: 0.055, blue: 0.065), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        AudioHapticsEngine.shared.playFilterTick()
                        settings.filterKey = "original"
                        dismiss()
                    } label: {
                        Text("Original")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(settings.filterKey == "original" ? XPanTheme.orange : .white.opacity(0.72))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(XPanTheme.orange)
                }
            }
            .navigationDestination(for: FilterCollection.self) { collection in
                FilterCollectionDetailView(
                    collection: collection,
                    onSelectAndClose: { key in
                        settings.filterKey = key
                        dismiss()
                    },
                    onImportCube: onImportCube,
                    onSaveRecipe: onSaveRecipe
                )
            }
            .onAppear {
                if let col = initialCollection, path.isEmpty {
                    path = [col]
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Top 5 Pinned Favorites Strip

    private var top5EditorSection: some View {
        let pinned = catalog.top5Entries(for: settings.pinnedFavorites)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("TOP 5 QUICK BAR", systemImage: "star.fill")
                    .font(.system(size: 11, weight: .black))
                    .tracking(1.3)
                    .foregroundColor(XPanTheme.amber)
                Spacer()
                Text("\(pinned.count)/5 pinned")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.45))
            }

            if pinned.isEmpty {
                Text("Tap ★ on any look below to pin up to 5 favorites to the main camera quick strip.")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.5))
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pinned) { entry in
                            let isSel = (entry.key == settings.filterKey)
                            HStack(spacing: 6) {
                                Button {
                                    AudioHapticsEngine.shared.playFilterTick()
                                    settings.filterKey = entry.key
                                    dismiss()
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(Self.accent(for: entry))
                                            .frame(width: 7, height: 7)
                                        Text(entry.name)
                                            .font(.system(size: 12, weight: isSel ? .bold : .semibold))
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)

                                Button {
                                    AudioHapticsEngine.shared.hapticSelection()
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        settings.togglePinFavorite(entry.key)
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundColor(.white.opacity(0.5))
                                        .padding(4)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.leading, 10)
                            .padding(.trailing, 6)
                            .padding(.vertical, 7)
                            .background(isSel ? XPanTheme.orange.opacity(0.24) : Color.white.opacity(0.08))
                            .overlay(
                                Capsule().stroke(isSel ? XPanTheme.orange : Color.white.opacity(0.12), lineWidth: 1)
                            )
                            .clipShape(Capsule())
                        }
                    }
                }
            }
        }
    }

    // MARK: - 6 Curated Collection Cards

    private var collectionsGridSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("COLLECTIONS")
                    .font(.system(size: 11, weight: .black))
                    .tracking(1.3)
                    .foregroundColor(.white.opacity(0.55))
                Spacer()
                Text("\(catalog.all().count) total looks")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.4))
            }

            let cols = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
            LazyVGrid(columns: cols, spacing: 10) {
                ForEach(FilterCollection.allCases) { col in
                    let count = catalog.entries(in: col).count
                    let colAccent = Self.collectionAccent(col)
                    NavigationLink(value: col) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: col.iconName)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(colAccent)
                                    .frame(width: 32, height: 32)
                                    .background(colAccent.opacity(0.16))
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                                Spacer()
                                Text("\(count)")
                                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.55))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.white.opacity(0.07))
                                    .clipShape(Capsule())
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(col.rawValue)
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundColor(.white)
                                    .lineLimit(1)
                                Text(col.tagline)
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.white.opacity(0.52))
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(13)
                        .frame(maxWidth: .infinity, minHeight: 108, alignment: .topLeading)
                        .background(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16)
                                .stroke(Color.white.opacity(0.10), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Custom .cube & Recipe Actions

    private var customActionsSection: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { onImportCube() }
            } label: {
                Label("Import .cube LUT", systemImage: "square.and.arrow.down")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(XPanTheme.orange.opacity(0.92))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { onSaveRecipe() }
            } label: {
                Label("Save Recipe", systemImage: "bookmark.fill")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Color.white.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.14), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    // MARK: - Live Search Results

    private var searchResultsView: some View {
        let hits = catalog.search(searchQuery)
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(hits.count) MATCHES")
                .font(.system(size: 10.5, weight: .black))
                .tracking(1.3)
                .foregroundColor(XPanTheme.orange)

            if hits.isEmpty {
                Text("No looks match \"\(searchQuery)\".")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.5))
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(hits) { entry in
                        LookLibraryRow(
                            entry: entry,
                            isSelected: entry.key == settings.filterKey,
                            isPinned: settings.isPinnedFavorite(entry.key),
                            onSelect: {
                                AudioHapticsEngine.shared.playFilterTick()
                                settings.filterKey = entry.key
                                dismiss()
                            },
                            onTogglePin: {
                                AudioHapticsEngine.shared.hapticSelection()
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    settings.togglePinFavorite(entry.key)
                                }
                            },
                            onDelete: (entry.customURL != nil || entry.savedPreset != nil) ? {
                                catalog.deleteCustomEntry(entry)
                            } : nil
                        )
                    }
                }
            }
        }
    }

    static func collectionAccent(_ col: FilterCollection) -> Color {
        switch col {
        case .leicaSignature: return XPanTheme.leicaRed
        case .filmAndCameras: return XPanTheme.amber
        case .cinemaPortrait: return XPanTheme.orange
        case .scenesEveryday: return Color(red: 0.36, green: 0.74, blue: 0.96)
        case .logPro:         return Color(red: 0.65, green: 0.72, blue: 0.84)
        case .customRecipes:  return Color(red: 0.35, green: 0.85, blue: 0.62)
        }
    }

    static func accent(for e: FilterEntry) -> Color {
        if e.isLunaAi { return XPanTheme.leicaRed }
        if e.cat == "Leica" { return XPanTheme.leicaRed }
        if e.cat == "Camera Looks" { return XPanTheme.amber }
        if e.cat == "XPan & Film" || e.cat == "Film" { return XPanTheme.orange }
        return Color(red: 0.45, green: 0.72, blue: 0.96)
    }

    static func subtitle(for e: FilterEntry) -> String {
        if e.isLunaAi {
            switch e.aiMode {
            case LeicaApkEngine.modeM3Monopan:
                return "M3Mono Silver-Halide · m3.bin + S-Curve + Bilinear Grain"
            case LeicaApkEngine.modeM9Vibrant:
                return "M9 Neural · Aspect-Fit MPSGraph + B43 + Exact Daylight"
            default:
                return "M9 Legendary · FilmInput + m9_distill + LCT1 + StockShading"
            }
        }
        if e.key.hasPrefix("cl_") {
            return "CameraLook · Exact ToneCatalog Curves & 3-Band Film Grain"
        }
        if e.customURL != nil { return "Imported .cube 3D LUT" }
        if e.savedPreset != nil { return "Saved Custom Recipe" }
        if e.xpan != nil { return "XPan Analog Halation & Film Math" }
        if e.preset == "original" { return "Unprocessed sensor output" }
        return e.cat
    }

    static func badge(for e: FilterEntry) -> String? {
        if e.aiMode == LeicaApkEngine.modeM3Monopan { return "M3" }
        if e.isLunaAi { return "M9" }
        if e.key.hasPrefix("cl_") { return "TONE" }
        if e.customURL != nil { return "CUBE" }
        return nil
    }
}

// MARK: - Collection Drill-Down View

struct FilterCollectionDetailView: View {
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var catalog = LutCatalog.shared

    let collection: FilterCollection
    let onSelectAndClose: (String) -> Void
    let onImportCube: () -> Void
    let onSaveRecipe: () -> Void

    var body: some View {
        let sections = catalog.sections(for: collection)
        ZStack {
            Color(red: 0.055, green: 0.055, blue: 0.065).ignoresSafeArea()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                    if collection == .customRecipes && sections.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "cube.transparent")
                                .font(.system(size: 32))
                                .foregroundColor(XPanTheme.orange.opacity(0.8))
                            Text("No custom .cube LUTs or saved recipes yet.")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.white.opacity(0.7))
                            Button {
                                onImportCube()
                            } label: {
                                Label("Import .cube File", systemImage: "square.and.arrow.down")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 10)
                                    .background(XPanTheme.orange)
                                    .clipShape(Capsule())
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        ForEach(sections) { sec in
                            Section {
                                ForEach(sec.items) { entry in
                                    LookLibraryRow(
                                        entry: entry,
                                        isSelected: entry.key == settings.filterKey,
                                        isPinned: settings.isPinnedFavorite(entry.key),
                                        onSelect: {
                                            AudioHapticsEngine.shared.playFilterTick()
                                            onSelectAndClose(entry.key)
                                        },
                                        onTogglePin: {
                                            AudioHapticsEngine.shared.hapticSelection()
                                            withAnimation(.easeInOut(duration: 0.18)) {
                                                settings.togglePinFavorite(entry.key)
                                            }
                                        },
                                        onDelete: (entry.customURL != nil || entry.savedPreset != nil) ? {
                                            catalog.deleteCustomEntry(entry)
                                        } : nil
                                    )
                                }
                            } header: {
                                HStack {
                                    Text(sec.title)
                                        .font(.system(size: 10.5, weight: .black))
                                        .tracking(1.3)
                                        .foregroundColor(FilterLibrarySheet.collectionAccent(collection))
                                    Spacer()
                                    Text(sec.subtitle)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.45))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(red: 0.08, green: 0.08, blue: 0.095).opacity(0.96))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
        }
        .navigationTitle(collection.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if collection == .customRecipes {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onImportCube()
                    } label: {
                        Label("+ .cube", systemImage: "plus")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(XPanTheme.orange)
                    }
                }
            }
        }
    }
}

// MARK: - Clean Look Row with Top-5 Pin Button

struct LookLibraryRow: View {
    let entry: FilterEntry
    let isSelected: Bool
    let isPinned: Bool
    let onSelect: () -> Void
    let onTogglePin: () -> Void
    let onDelete: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onSelect) {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(FilterLibrarySheet.accent(for: entry))
                        .frame(width: 4, height: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(.system(size: 14, weight: isSelected ? .bold : .semibold))
                            .foregroundColor(.white)
                        Text(FilterLibrarySheet.subtitle(for: entry))
                            .font(.system(size: 10.5))
                            .foregroundColor(.white.opacity(0.48))
                            .lineLimit(1)
                    }
                    Spacer()
                    if let tag = FilterLibrarySheet.badge(for: entry) {
                        Text(tag)
                            .font(.system(size: 9.5, weight: .black))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(entry.isLunaAi ? XPanTheme.leicaRed : Color.white.opacity(0.14))
                            .clipShape(Capsule())
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if entry.key != "original" {
                Button(action: onTogglePin) {
                    Image(systemName: isPinned ? "star.fill" : "star")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(isPinned ? XPanTheme.amber : .white.opacity(0.32))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
            }

            if let del = onDelete {
                Button(action: del) {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                        .foregroundColor(.red.opacity(0.8))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(isSelected ? XPanTheme.orange.opacity(0.18) : Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(isSelected ? XPanTheme.orange : Color.clear, lineWidth: 1.2)
                )
        )
    }
}

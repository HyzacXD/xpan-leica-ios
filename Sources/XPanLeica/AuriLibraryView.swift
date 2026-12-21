import PhotosUI
import SwiftUI

// MARK: - Auri album grid

struct AuriLibraryView: View {
    let onOpen: (UUID) -> Void
    let onDone: () -> Void

    private enum Filter: String, CaseIterable, Identifiable {
        case all = "All", favorites = "★ Favorites", raw = "RAW / PZ", xpan = "XPAN", night = "Night"
        var id: String { rawValue }

        func matches(_ a: AuriAsset) -> Bool {
            switch self {
            case .all: return true
            case .favorites: return a.isFavorite
            case .raw: return a.isRawDeveloped || a.hasDng
            case .xpan: return a.recipe.body.isXPan
            case .night: return a.captureMode == .night
            }
        }
    }

    @ObservedObject private var store = AuriLibraryStore.shared
    @State private var filter = Filter.all
    @State private var selecting = false
    @State private var selected: Set<UUID> = []
    @State private var pickerItem: PhotosPickerItem?
    @State private var busy: String?
    @State private var confirmDelete = false
    @State private var alertMsg: String?

    private var visible: [AuriAsset] { store.assets.filter(filter.matches) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                chips
                if visible.isEmpty { empty } else { grid.overlay(alignment: .bottomTrailing) { selectButton } }
                if selecting { selectionBar }
            }
            .background(Color(red: 0.055, green: 0.055, blue: 0.065).ignoresSafeArea())
            .overlay {
                if let busy {
                    ProgressView(busy)
                        .tint(XPanTheme.orange)
                        .foregroundColor(.white)
                        .padding(24)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .disabled(busy != nil)
            .navigationTitle(selecting ? "\(selected.count) Selected" : "Auri Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done", action: onDone).foregroundColor(.white)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Text("Photos").fontWeight(.semibold).foregroundColor(XPanTheme.orange)
                    }
                    .accessibilityLabel("Import from Photos")
                }
            }
            .alert("Auri Library", isPresented: Binding(get: { alertMsg != nil }, set: { if !$0 { alertMsg = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(alertMsg ?? "")
            }
            .confirmationDialog("Delete \(selected.count) \(selected.count == 1 ? "photo" : "photos") from Auri Library?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    store.delete(ids: selected)
                    selecting = false
                    selected = []
                }
            } message: {
                Text("The ungraded masters and edits are removed. Copies in Photos stay.")
            }
        }
        .onChange(of: pickerItem) { _, item in if let item { importPhoto(item) } }
        .onChange(of: filter) { _, _ in selected = [] } // never act on photos that are out of sight
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Filter.allCases) { f in
                    Button { filter = f } label: {
                        Text(f.rawValue)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(filter == f ? .black : .white.opacity(0.8))
                            .padding(.horizontal, 13).padding(.vertical, 7)
                            .background(filter == f ? XPanTheme.orange : Color.white.opacity(0.10))
                            .clipShape(Capsule())
                    }
                    .accessibilityAddTraits(filter == f ? .isSelected : [])
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.stack").font(.system(size: 38)).foregroundColor(XPanTheme.orange)
            Text(!store.isLoaded ? "Loading…" : store.assets.isEmpty ? "Photos you take appear here, ready to re-edit.\nTap Photos to import one." : "No photos match this filter.")
                .font(.system(size: 13))
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                ForEach(visible) { a in
                    Button {
                        if !selecting {
                            onOpen(a.id)
                        } else if selected.remove(a.id) == nil {
                            selected.insert(a.id)
                        }
                    } label: {
                        AuriThumb(asset: a)
                            .overlay(alignment: .bottomTrailing) {
                                if selecting {
                                    Image(systemName: selected.contains(a.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 21))
                                        .foregroundStyle(.white, XPanTheme.orange)
                                        .shadow(radius: 2)
                                        .padding(6)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected.contains(a.id) ? .isSelected : [])
                    .contextMenu {
                        Button { store.toggleFavorite(id: a.id) } label: {
                            Label(a.isFavorite ? "Remove Favorite" : "Favorite", systemImage: a.isFavorite ? "star.slash" : "star")
                        }
                        Button(role: .destructive) {
                            selected = [a.id]
                            confirmDelete = true
                        } label: { Label("Delete…", systemImage: "trash") }
                    }
                }
            }
        }
        .contentMargins(.bottom, selecting ? 0 : 76, for: .scrollContent) // the last row can scroll clear of the button
    }

    @ViewBuilder private var selectButton: some View {
        if !selecting {
            Button { setSelecting(true) } label: {
                Label("Select", systemImage: "checkmark.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .shadow(color: .black.opacity(0.4), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            .padding(16)
        }
    }

    private func setSelecting(_ on: Bool) {
        withAnimation(.easeOut(duration: 0.18)) { selecting = on }
        selected = []
    }

    /// Cancel sits where the Select button was.
    private var selectionBar: some View {
        HStack(spacing: 24) {
            Group {
                Button("Export to Photos", action: exportSelected).foregroundColor(XPanTheme.orange)
                Button("Delete", role: .destructive) { confirmDelete = true }.foregroundColor(.red)
            }
            .disabled(selected.isEmpty)
            .opacity(selected.isEmpty ? 0.4 : 1)
            Spacer()
            Button("Cancel") { setSelecting(false) }.foregroundColor(.white)
        }
        .font(.system(size: 15, weight: .semibold))
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color(white: 0.1))
    }

    private func importPhoto(_ item: PhotosPickerItem) {
        busy = "Importing…"
        Task {
            defer { busy = nil; pickerItem = nil }
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadUnknown) }
                let a = try await store.importFromData(data)
                // The published list is updated on the main queue just before this continues; make sure it has arrived
                while store.asset(a.id) == nil { try await Task.sleep(nanoseconds: 20_000_000) }
                onOpen(a.id)
            } catch {
                alertMsg = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    private func exportSelected() {
        let batch = store.assets.filter { selected.contains($0.id) }
        Task {
            var failed = 0
            for (i, a) in batch.enumerated() {
                busy = "Exporting \(i + 1) of \(batch.count)…"
                do { try await AuriLabExporter.export(a, params: a.recipe.renderParams) } catch { failed += 1 }
            }
            busy = nil
            selecting = false
            selected = []
            alertMsg = failed == 0 ? "Saved \(batch.count) \(batch.count == 1 ? "photo" : "photos") to Photos." : "\(failed) of \(batch.count) photos could not be exported."
        }
    }
}

private struct AuriThumb: View {
    let asset: AuriAsset
    @State private var image: UIImage?

    private var badges: [String] {
        var b: [String] = []
        if asset.normalAlgo == .processZero { b.append("PZ") } else if asset.isRawDeveloped { b.append("RAW") }
        if asset.captureMode == .up { b.append("UP") }
        if asset.captureMode == .night { b.append("NIGHT") }
        if asset.recipe.body.isXPan { b.append("XPAN") }
        if asset.hasDng { b.append("DNG") }
        return b
    }

    var body: some View {
        Color(white: 0.12)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .overlay(alignment: .topTrailing) {
                if asset.isFavorite {
                    Image(systemName: "star.fill").font(.system(size: 11)).foregroundColor(XPanTheme.amber).shadow(radius: 2).padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 3) {
                    ForEach(badges, id: \.self) {
                        Text($0)
                            .font(.system(size: 8, weight: .black))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4).padding(.vertical, 2)
                            .background(Color.black.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                }
                .padding(5)
            }
            .contentShape(Rectangle())
            .task(id: asset.editedAt) {
                let a = asset
                image = await Task.detached(priority: .userInitiated) { AuriLibraryStore.shared.loadThumbnail(for: a) }.value
            }
            .accessibilityLabel("Photo, \(asset.createdAt.formatted(date: .abbreviated, time: .shortened))\(badges.isEmpty ? "" : ", " + badges.joined(separator: ", "))\(asset.isFavorite ? ", favorite" : "")")
    }
}

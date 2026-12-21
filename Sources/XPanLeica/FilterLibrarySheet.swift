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
                            TextField("Search looks...", text: $searchQuery)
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
                Label("QUICK BAR", systemImage: "star.fill")
                    .font(.system(size: 11, weight: .black))
                    .tracking(1.3)
                    .foregroundColor(XPanTheme.amber)
                Spacer()
                Text("\(pinned.count)/5 pinned")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.45))
            }

            if pinned.isEmpty {
                Text("Tap ★ on any look to pin it here.")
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
                Text("\(catalog.all().count) looks")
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
        if e.customURL != nil { return "Custom .cube LUT" }
        if e.savedPreset != nil { return "Saved recipe" }
        if let brief = briefDescriptions[e.key] { return brief }
        return LeicaFilterPipeline.resolve(for: e).shortDescription
    }

    static func badge(for e: FilterEntry) -> String? {
        if e.customURL != nil { return "CUBE" }
        if e.savedPreset != nil { return "RECIPE" }
        return LeicaFilterPipeline.resolve(for: e).badge
    }

    private static let briefDescriptions: [String: String] = [
        // Leica Neural (3)
        "leica_m9_neural": "Legendary M9 colors",
        "leica_m9_vibrant": "Vivid M9 punch",
        "leica_m3_monopan": "Classic silver-halide B&W",

        // Leica Signature (30)
        "original": "Natural camera output",
        "leica_authentic": "Deep Leica contrast",
        "leica_vibrant": "Bright, vivid Leica color",
        "l_cls": "Timeless film-like Leica",
        "l_cnt": "Modern crisp street tone",
        "l_chr": "Rich slide-film depth",
        "l_etn": "Warm nostalgic highlights",
        "l_brs": "Golden brass warmth",
        "l_tel": "Cool cinema teal",
        "l_ia": "Signature Leica monochrome",
        "bw_nat": "Natural tonal B&W",
        "bw_hc": "High-contrast monochrome",
        "leica_sepia": "Warm vintage sepia",
        "leica_blue": "Cool cyanotype blue",
        "leica_m9": "Classic M9 CCD look",
        "cv_bixi_common": "Balanced daylight Leica",
        "cv_bixi_night": "Moody low-light Leica",
        "leica_90_soft": "Soft portrait glow",
        "lv3_1": "Classic balanced color",
        "lv3_2": "Deep moody shadows",
        "lv3_3": "Earthy olive greens",
        "lv3_4": "Warm golden daylight",
        "lv3_5": "Cool metallic silver",
        "m9_ccd_classic": "Iconic M9 CCD color",
        "m9_ccd_natural": "Clean true-to-life CCD",
        "m9_ccd_warm": "Warm golden CCD tone",
        "m9_ccd_ext_1": "Rich night CCD color",
        "m9_ccd_ext_2": "Punchy saturated CCD",
        "eff_tbw": "Toned darkroom B&W",
        "norm_classic_mono": "Clean classic monochrome",

        // Camera Looks (23)
        "cl_ricoh_gr3": "Gritty street contrast",
        "cl_sigma_bf": "Clean sculptural tones",
        "cl_fuji_cc2": "Muted documentary chrome",
        "cl_pearl": "Luminous pearlescent glow",
        "cl_pocket": "Crisp everyday color",
        "cl_fuji_nn": "Soft nostalgic negative",
        "cl_fuji_nc": "Classic matte film print",
        "cl_ricoh_pos": "Bold positive film",
        "cl_ricoh_neg": "Soft understated negative",
        "cl_allround_400": "Versatile 400-speed film",
        "cl_hassel_blue": "Cool medium-format blues",
        "cl_kodak_5207": "Daylight cinema stock",
        "cl_fuji_cc": "Subtle editorial chrome",
        "cl_800t_cool": "Cool tungsten night film",
        "cl_fuji_c200": "Everyday consumer 35mm",
        "cl_canon_g7x2": "Warm compact-camera color",
        "cl_kodak_5219": "Rich tungsten cinema stock",
        "cl_classic_u": "Vintage universal film",
        "cl_canon_g12": "Retro CCD compact look",
        "cl_kodak_64": "Crisp vintage slide film",
        "cl_portra_160": "Soft portrait skin tones",
        "cl_hassel_blue2": "Refined medium-format blue",
        "cl_lumix_s9": "Warm golden-hour look",

        // XPan & Film (13)
        "xpan_natural": "Clean panoramic color",
        "xpan_portrait": "Gentle skin highlights",
        "xpan_landscape": "Crisp scenic depth",
        "xpan_chrome": "Punchy panoramic slide",
        "xpan_golden": "Warm sunset glow",
        "xpan_mono": "Dramatic wide B&W",
        "xpan_fuji": "Classic green-tinted film",
        "xpan_zeiss": "Crisp optical contrast",
        "xpan_portra400": "Warm grain & halation",
        "xpan_ektar100": "Vivid fine-grain color",
        "xpan_velvia50": "Deep landscape saturation",
        "xpan_trix400": "Gritty classic 400 B&W",
        "xpan_cinestill800t": "Tungsten red halation",
        "xpan_vivo_film": "Warm cream & teal cinema film",

        // Film Stocks (21)
        "film_cc": "Crisp positive film",
        "film_nc": "Soft classic negative",
        "norm_fe250": "Warm daylight 250 film",
        "norm_fr500": "Grainy high-speed 500",
        "norm_c50d": "Fine-grain daylight cinema",
        "norm_c64": "Warm vintage slide",
        "norm_g200": "Golden everyday 200 film",
        "norm_h400": "Grainy 400-speed B&W",
        "norm_p100f": "Fine pastel slide film",
        "norm_p160nc": "Neutral portrait negative",
        "norm_p400h": "Airy pastel film glow",
        "norm_v5207": "Balanced daylight cinema",
        "norm_bf70": "Retro medium-format film",
        "norm_f50": "Rich fine-grain slide",
        "norm_r600": "Instant film color",
        "norm_600f": "Faded instant print",
        "norm_film": "Classic 35mm film",
        "norm_neg_film": "Muted negative print",
        "norm_filene": "Soft cine-film grain",
        "norm_classical": "Timeless vintage tone",
        "norm_bbp": "Deep moody print",

        // Cinematic (20)
        "eff_fbld": "Soft dreamy bloom",
        "eff_rh": "Warm crimson highlights",
        "eff_tc": "Cool teal cinema grade",
        "eff_db": "Deep midnight blue",
        "eff_ltg": "Fresh cinematic green",
        "eff_rl": "Dramatic red neon",
        "norm_blackgold": "Moody black & gold",
        "norm_blackice": "Crisp icy shadows",
        "norm_sibopenk": "Neon magenta & cyan",
        "norm_green_night": "Moody emerald night",
        "norm_green_orange": "Bold green & amber",
        "vid_blackgold": "Cinema black & gold",
        "vid_central": "Urban film grade",
        "vid_fantasy": "Dreamy pastel cinema",
        "vid_lost": "Melancholic muted tone",
        "vid_meet": "Warm romantic film",
        "vid_nordic": "Cool minimalist nordic",
        "vid_rome": "Sunlit European warmth",
        "vid_summer": "Bright nostalgic summer",
        "vid_wind": "Airy indie film tone",

        // Portrait (30)
        "xpan_zeiss_portrait": "Crisp clear Zeiss skin tones",
        "pstyle_hc": "Bold street contrast",
        "pstyle_ht": "Crisp street texture",
        "pstyle_bw": "Gritty street B&W",
        "pstar_clear": "Clear luminous skin",
        "pstar_warm": "Warm sunlit portrait",
        "pstar_cool": "Cool studio portrait",
        "pstar_soft": "Gentle soft-focus skin",
        "pstar_film": "Filmic portrait look",
        "pstar_movie": "Cinematic portrait tone",
        "pstar_dream": "Dreamy soft highlights",
        "pstar_grace": "Refined graceful skin",
        "pstar_light": "Airy bright portrait",
        "pstar_lighting": "Sculpted studio light",
        "pstar_brown": "Warm bronze portrait",
        "pstar_pink": "Rosy blush portrait",
        "pstar_comic": "Bold graphic contrast",
        "pstar_princess": "Delicate pastel skin",
        "pstar_queen": "Rich editorial portrait",
        "mk_soft": "Soft natural blush",
        "mk_sweet": "Sweet rosy skin",
        "mk_cool": "Cool clean complexion",
        "mk_hardline": "Crisp sculpted contrast",
        "lt2_red": "Vibrant red glow",
        "lt2_dazzling": "Radiant bright highlights",
        "lt2_dreamland": "Soft dreamy aura",
        "lt2_gorgeous": "Rich warm glamour",
        "lt2_lanshan": "Cool misty twilight",
        "lt2_nostalgia": "Warm nostalgic haze",
        "lt2_rainbow": "Prismatic color wash",

        // Lighting (15)
        "light_2_bright_red": "Vibrant red studio wash",
        "light_2_dazzling": "Bright studio sparkle",
        "light_2_dreamland": "Dreamy studio haze",
        "light_2_gorgeous": "Warm glamour lighting",
        "light_2_lanshan": "Cool dusk studio light",
        "light_2_nostalgia": "Warm vintage studio",
        "light_2_rainbow": "Prismatic studio wash",
        "light_dot": "Playful bokeh light",
        "light_holi": "Colorful festival glow",
        "light_leaf": "Dappled leaf shadows",
        "light_movie": "Dramatic cinema key light",
        "light_nature": "Soft natural window light",
        "light_rainbow": "Prism rainbow flare",
        "light_shutter": "Venetian blind shadows",
        "light_stage": "Bold stage spotlight",

        // Standard / Everyday (51)
        "norm_nature": "Natural everyday color",
        "norm_neutral": "Balanced neutral tone",
        "norm_original": "Clean subtle grade",
        "norm_distinct": "Crisp vivid contrast",
        "norm_clearness": "Bright airy clarity",
        "norm_freshness": "Fresh cool daylight",
        "norm_brightshining": "Luminous bright highlights",
        "norm_cold_white": "Crisp cool whites",
        "norm_whitening": "Clean bright skin",
        "norm_light": "Soft airy brightness",
        "norm_soft": "Gentle low contrast",
        "norm_warm": "Cozy golden warmth",
        "norm_warm_blue": "Warm sun & cool shadows",
        "norm_fade": "Soft faded blacks",
        "norm_quiet": "Calm muted tones",
        "norm_mint": "Fresh mint greens",
        "norm_oxygen": "Airy cool pastels",
        "norm_summer": "Bright sunny warmth",
        "norm_holiday": "Sunlit vacation warmth",
        "norm_japanese": "Airy Japanese film",
        "norm_latte": "Creamy warm neutrals",
        "norm_cookie": "Warm toasted tones",
        "norm_berry": "Rich berry tint",
        "norm_orange_honey": "Sweet amber glow",
        "norm_pink": "Soft rose tint",
        "norm_pink_orange": "Warm peach blush",
        "norm_forest_green": "Deep lush greens",
        "norm_lit_art": "Soft editorial mood",
        "norm_lively": "Bright energetic color",
        "norm_mysterious": "Deep moody shadows",
        "norm_romance": "Soft romantic warmth",
        "norm_first": "Dreamy pastel warmth",
        "norm_lilt": "Light breezy tone",
        "norm_wb": "Crisp high-key B&W",
        "norm_dolby": "Punchy cinema contrast",
        "norm_dolby_b": "Bright cinema pop",
        "norm_hdr2sdr": "Balanced HDR tone",
        "ai_agave": "Earthy desert greens",
        "ai_fresh_blue": "Crisp sky blues",
        "ai_soda": "Cool fizzy cyan",
        "ai_south_france": "Sunlit Provence warmth",
        "ai_spring": "Fresh spring greens",
        "ai_sunny": "Warm sunlit meadow",
        "ai_sunset": "Golden sunset glow",
        "ai_sunset_gold": "Rich golden-hour amber",
        "ai_to": "Classic teal & orange",
        "cg_distinct": "Vibrant graphic pop",
        "cg_pink": "Soft graphic pink",
        "cg_spring": "Fresh pastel spring",
        "beauty_dusk": "Warm twilight glow",
        "hdr_flower": "Vivid floral highlights",

        // AI Scenes (33)
        "scene_autumn": "Warm autumn foliage",
        "scene_backlight": "Balanced backlit glow",
        "scene_beach": "Bright coastal blues",
        "scene_buddha": "Warm temple gold",
        "scene_building": "Crisp architecture",
        "scene_candlelight": "Warm candlelit mood",
        "scene_car": "Glossy metallic contrast",
        "scene_cat": "Soft pet fur detail",
        "scene_city": "Crisp urban tones",
        "scene_cloud": "Dramatic cloud depth",
        "scene_common": "Balanced everyday look",
        "scene_cow": "Natural pasture tones",
        "scene_curry": "Rich spiced warmth",
        "scene_diving": "Clear underwater blues",
        "scene_doc": "Crisp readable contrast",
        "scene_flower": "Vibrant floral color",
        "scene_food": "Rich appetizing tones",
        "scene_grass": "Lush meadow greens",
        "scene_green_plants": "Deep botanical greens",
        "scene_human": "Natural skin tones",
        "scene_jewelry": "Sparkling metallic luster",
        "scene_maple_leaves": "Rich crimson foliage",
        "scene_motorbike": "Bold street contrast",
        "scene_night": "Clean night highlights",
        "scene_overcast": "Soft cloudy balance",
        "scene_ppt": "Crisp slide clarity",
        "scene_sea": "Deep ocean blues",
        "scene_silhouette": "Bold shadowed contrast",
        "scene_sky": "Rich clear skies",
        "scene_snow": "Crisp clean whites",
        "scene_succulent": "Soft sage greens",
        "scene_sunrise_sunset": "Glowing golden sky",
        "scene_temple": "Warm heritage tones",

        // Log / Pro (13)
        "log_709": "Log to standard color",
        "log_film1": "Log cinematic film 1",
        "log_film2": "Log cinematic film 2",
        "log_film3": "Log cinematic film 3",
        "n_tone_p": "Brighter contrast",
        "n_tone_m": "Softer contrast",
        "n_vib_p": "Richer color",
        "n_vib_m": "Muted color",
        "n_temp_p": "Warmer balance",
        "n_temp_m": "Cooler balance",
        "n_tune_p": "Punchier midtones",
        "n_tune_m": "Gentler midtones",
        "hdr_tone": "Expanded dynamic range"
    ]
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
                            Text("No custom LUTs or recipes yet.")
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

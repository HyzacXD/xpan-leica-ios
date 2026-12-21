import SwiftUI
import UniformTypeIdentifiers

struct GCamCameraView: View {
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var catalog = LutCatalog.shared
    @ObservedObject private var aperture = ApertureSettings.shared
    @ObservedObject private var library = AuriLibraryStore.shared
    @StateObject private var camera = CameraEngine()

    let onReplayIntro: () -> Void

    // Active capture & control states
    @State private var activeMode: CaptureMode = .normal
    @State private var manualParams = ManualCamParams()
    @State private var suppressManualParamsSync = false
    @State private var palette = PaletteSelection()
    @State private var adjust = ColorAdjust()

    // Sheets & drawers
    @State private var showFilterSheet = false
    @State private var filterSheetLutOnly = false
    @State private var showFilterLibrary = false
    @State private var libraryInitialCollection: FilterCollection? = nil
    @State private var showProSheet = false
    @State private var showMoreSheet = false
    @State private var showApertureSheet = false
    @State private var showSettings = false
    @State private var showFramePicker = false
    @State private var showPhotoLab = false
    @State private var showCubeImporter = false

    // Filter sheet state
    @State private var activeFilterCategory = "All"
    @State private var filterSearchQuery = ""
    @State private var showSavePresetPrompt = false
    @State private var newPresetName = ""

    // Viewfinder HUD states
    @State private var focusPoint: CGPoint? = nil
    @State private var focusDimmed = false
    @State private var focusDimWork: DispatchWorkItem? = nil
    @State private var showZoomHud = false
    @State private var zoomHudTimer: Timer?
    @State private var pinchBaseZoom: CGFloat = 1.0
    @State private var zoomDialExpanded = false
    @State private var zoomDialCollapseTimer: Timer?
    @State private var modeSplashText: String? = nil
    @State private var curtainAlpha: Double = 0
    @State private var thumbScale: CGFloat = 1.0

    // Mechanical Self-Timer state
    @State private var selfTimerEnabled = false
    @State private var selfTimerWindSec: Double = 3.0
    @State private var selfTimerCountdown: Double = 0
    @State private var selfTimerRunning = false
    @State private var selfTimerObj: Timer?

    // Toast alert & shutter hold-to-burst state
    @State private var toastText: String? = nil
    @State private var shutterPressed: Bool = false
    @State private var burstArmWork: DispatchWorkItem? = nil
    @State private var burstTriggeredThisPress: Bool = false
    @State private var stopTriggeredOnDown: Bool = false

    private var activeFilterEntry: FilterEntry {
        catalog.byKey(settings.filterKey)
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            // Always clear the Dynamic Island / notch using the real UIWindow safe area
            let windowTop = Self.windowSafeAreaInsets.top
            let windowBot = Self.windowSafeAreaInsets.bottom
            let topPad = max(geo.safeAreaInsets.top, windowTop, 16) + 4
            let botPad = max(geo.safeAreaInsets.bottom, windowBot, 10)
            // Keep bottomDockH constant so the viewfinder never jumps when the semicircle zoom wheel opens!
            let bottomDockH: CGFloat = 54 + 88 + 44 + 14 + botPad
            let stageTop = topPad + 52
            let stageH = max(180, h - stageTop - bottomDockH)

            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    // 1. TOP BAR (GCamUI Vertical Layout)
                    topBar
                        .padding(.top, topPad)
                        .frame(height: 52 + topPad, alignment: .bottom)

                    // 2. VIEWFINDER STAGE
                    ZStack {
                        viewfinderStage(availW: w, availH: stageH)
                            .zIndex(0)

                        // Status Badge Strip overlaid at top of viewfinder stage
                        VStack {
                            statusBadgeStrip
                                .padding(.top, 8)
                            Spacer()
                        }
                        .zIndex(10)
                    }
                    .frame(width: w, height: stageH)

                    // 3. BOTTOM CONTROL DOCK
                    bottomDock(w: w, botPad: botPad)
                        .frame(height: bottomDockH)
                }

                // 3.5 FLOATING CURVED SEMICIRCLE ARC ZOOM WHEEL (Full 132pt hit area, zero layout jump!)
                if zoomDialExpanded {
                    VStack {
                        Spacer()
                        SemicircleArcZoomWheel(
                            stops: camera.lensStops,
                            currentZoom: camera.currentZoom,
                            minZoom: camera.macroModeEnabled ? 0.5 : camera.minDisplayZoom,
                            maxZoom: camera.macroModeEnabled ? 3.0 : camera.maxDisplayZoom,
                            focalMM: camera.currentFocalMM,
                            physicalLensTag: camera.activePhysicalLensTag,
                            onContinuousZoom: { z in
                                camera.setContinuousZoom(z)
                                pinchBaseZoom = z
                                revealZoomHud()
                            },
                            onInteractionActive: { cancelZoomDialCollapse() },
                            onInteractionEnded: { scheduleZoomDialCollapse() },
                            onDismiss: {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    zoomDialExpanded = false
                                }
                            }
                        )
                        .padding(.bottom, 88 + 44 + 14 + botPad)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.90, anchor: .bottom)))
                    .zIndex(16)
                }

                // 4. SLIDE-UP BOTTOM SHEETS (Portrait GCam Style)
                if showFilterSheet {
                    sheetBackdrop { showFilterSheet = false }
                    VStack {
                        Spacer()
                        filterAndPaletteSheet(h: h)
                    }
                    .transition(.move(edge: .bottom))
                    .zIndex(20)
                }

                if showProSheet {
                    sheetBackdrop { showProSheet = false }
                    VStack {
                        Spacer()
                        proManualSheet(h: h)
                    }
                    .transition(.move(edge: .bottom))
                    .zIndex(20)
                }

                if showMoreSheet {
                    sheetBackdrop { showMoreSheet = false }
                    VStack {
                        Spacer()
                        quickMenuSheet()
                    }
                    .transition(.move(edge: .bottom))
                    .zIndex(20)
                }

                if showApertureSheet {
                    // Undimmed backdrop: the viewfinder behind the sheet is the live preview of the effect
                    Color.white.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { showApertureSheet = false } }
                        .zIndex(19)
                    VStack {
                        Spacer()
                        ApertureSheet(settings: aperture) {
                            withAnimation(.easeOut(duration: 0.2)) { showApertureSheet = false }
                        }
                    }
                    .transition(.move(edge: .bottom))
                    .zIndex(20)
                }

                // 5. VERTICAL MODE SPLASH CUTSCENE
                if let splash = modeSplashText {
                    VerticalModeSplashOverlay(title: splash)
                        .transition(.opacity)
                        .zIndex(35)
                }

                // 6. TOAST BANNER (never intercepts touches; clears status strip & sub-mode switcher)
                if let msg = toastText {
                    let hasSubModeBar = !camera.isCapturing && (activeMode == .hq || activeMode == .hqRaw || activeMode == .up)
                    VStack {
                        Text(msg)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Color(white: 0.14).opacity(0.94))
                            .overlay(Capsule().stroke(XPanTheme.orange.opacity(0.5), lineWidth: 1))
                            .clipShape(Capsule())
                            .padding(.top, topPad + (hasSubModeBar ? 140 : 94))
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(40)
                }
            }
        }
        .ignoresSafeArea()
        .background(
            CaptureButtonsView(isEnabled: captureButtonsEnabled, onPress: shutterDown) { shutterUp(cancelled: $0) }
        )
        .onChange(of: captureButtonsEnabled) { _, on in if !on { shutterUp(cancelled: true) } }
        .onAppear {
            syncRenderParams()
            camera.start()
        }
        .onDisappear {
            camera.stop()
            stopSelfTimer()
        }
        .onChange(of: settings.filterKey) { _, _ in syncRenderParams() }
        .onChange(of: settings.filterStrength) { _, _ in syncRenderParams() }
        .onChange(of: settings.leicaStyle) { _, _ in syncRenderParams() }
        .onChange(of: settings.authenticLighting) { _, _ in syncRenderParams() }
        .onChange(of: settings.body) { _, _ in syncRenderParams() }
        .onChange(of: settings.frameStyle) { _, _ in syncRenderParams() }
        .onChange(of: settings.autoFrame) { _, _ in syncRenderParams() }
        .onChange(of: settings.showLunaLogo) { _, _ in syncRenderParams() }
        .onChange(of: settings.customDeviceName) { _, _ in syncRenderParams() }
        .onChange(of: settings.customSubtitle) { _, _ in syncRenderParams() }
        .onChange(of: settings.masterLensLabel) { _, _ in syncRenderParams() }
        .onChange(of: activeMode) { _, newMode in
            camera.handleModeChanged(to: newMode, manualParams: manualParams)
            syncRenderParams()
        }
        .onChange(of: aperture.params) { _, _ in syncRenderParams() }
        .onChange(of: wantsLiDAR, initial: true) { _, on in camera.setLiDARDepthWanted(on) }
        .onChange(of: focusPoint) { _, pt in if pt == nil { aperture.clearFocus() } }
        .onChange(of: camera.activePhysicalLensTag) { _, _ in lensDidChange() }
        .onChange(of: camera.isFrontCamera) { _, _ in lensDidChange() }
        .onChange(of: camera.currentAperture) { _, _ in syncRenderParams() }
        .onChange(of: palette) { _, _ in syncRenderParams() }
        .onChange(of: adjust) { _, _ in syncRenderParams() }
        .onChange(of: manualParams) { _, newVal in
            if suppressManualParamsSync {
                suppressManualParamsSync = false
                return
            }
            camera.applyManualParams(newVal)
        }
        .onChange(of: camera.curtainFlashToken) { _, _ in triggerCurtainFlash() }
        .onChange(of: camera.lastSavedThumbnail) { _, _ in bounceThumb() }
        .onChange(of: camera.lastErrorToast) { _, msg in
            if let m = msg { showToast(m) }
        }
        .onChange(of: camera.isTapFocusActive) { _, active in
            if !active && !camera.isAeAfLocked {
                focusDimWork?.cancel()
                withAnimation(.easeOut(duration: 0.25)) {
                    focusPoint = nil
                    focusDimmed = false
                }
            }
        }
        .onChange(of: camera.tapFocusSettled) { _, settled in
            if settled && !camera.isAeAfLocked {
                scheduleFocusReticleDim()
            }
        }
        .fullScreenCover(isPresented: $showSettings) {
            SettingsView(
                camera: camera,
                onOpenFrames: {
                    showSettings = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { showFramePicker = true }
                },
                onReplayIntro: {
                    showSettings = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onReplayIntro() }
                }
            )
        }
        .sheet(isPresented: $showFramePicker) {
            FramePickerSheet(
                sampleImage: camera.lastCapturedFull ?? BundledMedia.image("tour_xpan.jpg"),
                sampleExif: camera.lastCapturedExif,
                filterName: activeFilterEntry.name
            )
        }
        .sheet(isPresented: $showFilterLibrary) {
            FilterLibrarySheet(
                initialCollection: libraryInitialCollection,
                onImportCube: { showCubeImporter = true },
                onSaveRecipe: {
                    newPresetName = "\(activeFilterEntry.name) Recipe"
                    showSavePresetPrompt = true
                }
            )
        }
        .fullScreenCover(isPresented: $showPhotoLab) {
            AuriLabRootView(
                // With the library switched off, the last capture can still be graded until the app closes
                sessionImage: settings.saveToAuriLibrary ? nil : camera.lastCapturedFull,
                sessionExif: camera.lastCapturedExif
            )
        }
        .fileImporter(
            isPresented: $showCubeImporter,
            allowedContentTypes: [UTType.data, UTType.text],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    let entry = try catalog.importCube(from: url)
                    settings.filterKey = entry.key
                    activeFilterCategory = "Custom"
                    showToast("Imported LUT: \(entry.name)")
                } catch {
                    showToast("LUT Import Failed: \(error.localizedDescription)")
                }
            case .failure(let err):
                showToast(err.localizedDescription)
            }
        }
        .alert("Save Custom Filter", isPresented: $showSavePresetPrompt) {
            TextField("Filter name", text: $newPresetName)
            Button("Save") { saveCurrentAsPreset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves current filter, Leica style, 2D Palette, and Pro color adjustments.")
        }
    }

    // MARK: - 1. Top Bar (Dynamic Island Clear: Gear · Flash · Format Pill | Leica Style · LUT · Edit)

    private var topBar: some View {
        HStack(spacing: 0) {
            // Left cluster: Gear + Flash + Format Pill (clear of Dynamic Island center!)
            HStack(spacing: 7) {
                topIconButton(systemName: "gearshape.fill", active: false) {
                    showSettings = true
                }
                topIconButton(
                    systemName: camera.flashMode == 0 ? "bolt.slash.fill" : (camera.flashMode == 1 ? "bolt.fill" : "flashlight.on.fill"),
                    active: camera.flashMode != 0
                ) {
                    camera.cycleFlash()
                }
                if !settings.body.isXPan {
                    Menu {
                        ForEach(CaptureBody.photoAspectRatios) { b in
                            Button {
                                AudioHapticsEngine.shared.playFilterTick()
                                settings.body = b
                            } label: {
                                if settings.body == b {
                                    Label(b.menuTitle, systemImage: "checkmark")
                                } else {
                                    Text(b.menuTitle)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(settings.body.pillLabel)
                                .font(.system(size: 12, weight: .black))
                                .italic()
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(
                                    LinearGradient(colors: [XPanTheme.orange, Color(red: 0.89, green: 0.36, blue: 0.05)], startPoint: .top, endPoint: .bottom)
                                )
                        )
                    }
                }
            }
            .padding(.leading, 10)

            Spacer(minLength: 6)

            // Right cluster: Leica Style + Authentic Lighting Toggle + Pro Edit
            HStack(spacing: 7) {
                Button {
                    AudioHapticsEngine.shared.playFilterTick()
                    let next = (settings.leicaStyle.rawValue + 1) % LeicaGlobalStyle.allCases.count
                    settings.leicaStyle = LeicaGlobalStyle(rawValue: next) ?? .off
                    showToast("Leica Style: \(settings.leicaStyle.label)")
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(settings.leicaStyle == .off ? Color.white.opacity(0.35) : XPanTheme.leicaRed)
                            .frame(width: 7.5, height: 7.5)
                        Text(settings.leicaStyle == .off ? "LEICA" : settings.leicaStyle.shortLabel)
                            .font(.system(size: 11, weight: .black))
                            .tracking(0.4)
                    }
                    .foregroundColor(settings.leicaStyle == .off ? .white.opacity(0.82) : .white)
                    .padding(.horizontal, 9.5)
                    .padding(.vertical, 7.5)
                    .background(
                        settings.leicaStyle == .off
                            ? Color(white: 0.14).opacity(0.92)
                            : XPanTheme.leicaRed.opacity(0.26)
                    )
                    .overlay(
                        Capsule().stroke(
                            settings.leicaStyle == .off ? Color.white.opacity(0.16) : XPanTheme.leicaRed,
                            lineWidth: settings.leicaStyle == .off ? 1 : 1.4
                        )
                    )
                    .clipShape(Capsule())
                }

                // Dedicated Authentic Lighting Toggle (FilmInput + LCT1 + LeicaDaylight + StockShading + Vision Person Mask!)
                Button {
                    AudioHapticsEngine.shared.playFilterTick()
                    settings.authenticLighting.toggle()
                    showToast(settings.authenticLighting ? "Authentic Lighting: ON (DSLR S-Curve)" : "Authentic Lighting: OFF")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: settings.authenticLighting ? "sun.max.fill" : "sun.max")
                            .font(.system(size: 11, weight: .bold))
                        Text("LIGHT")
                            .font(.system(size: 10.5, weight: .black))
                            .tracking(0.3)
                    }
                    .foregroundColor(settings.authenticLighting ? .black : .white.opacity(0.82))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7.5)
                    .background(settings.authenticLighting ? XPanTheme.amber : Color(white: 0.14).opacity(0.92))
                    .overlay(
                        Capsule().stroke(
                            settings.authenticLighting ? XPanTheme.amber : Color.white.opacity(0.16),
                            lineWidth: settings.authenticLighting ? 1.4 : 1
                        )
                    )
                    .clipShape(Capsule())
                }

                topIconButton(systemName: "slider.horizontal.3", active: !adjust.isZero || !manualParams.isAutoExposure) {
                    AudioHapticsEngine.shared.playFilterTick()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        closeOtherSheets(except: .pro)
                        showProSheet.toggle()
                    }
                }
            }
            .padding(.trailing, 10)
        }
        .frame(height: 46)
    }

    private static var windowSafeAreaInsets: UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWin = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first
        return keyWin?.safeAreaInsets ?? .zero
    }

    private func topIconButton(systemName: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(active ? XPanTheme.orange : .white.opacity(0.9))
                .frame(width: 38, height: 38)
                .background(Color(white: 0.14).opacity(0.9))
                .clipShape(Circle())
                .overlay(Circle().stroke(active ? XPanTheme.orange.opacity(0.7) : Color.white.opacity(0.12), lineWidth: 1))
        }
    }

    // MARK: - 2. Status Badge Strip (LED · Active Engine · Mode Controls · AE/AF Lock)

    private var statusBadgeStrip: some View {
        VStack(spacing: 6) {
            HStack(spacing: 7) {
                // Processing LED (Red = exposing, Amber = background queue draining, Green = ready)
                let ledColor: Color = camera.isCapturing ? .red : (camera.processingQueueCount > 0 ? XPanTheme.amber : Color.green.opacity(0.75))
                Circle()
                    .fill(ledColor)
                    .frame(width: 8, height: 8)
                    .shadow(color: ledColor, radius: 4)
                    .padding(.leading, 14)

                // Interactive Capture Engine Pill (cycles Hardware ISP -> RAW 1x HDR+ -> Process Zero)
                Button {
                    AudioHapticsEngine.shared.playFilterTick()
                    let next = (settings.normalAlgo.rawValue + 1) % NormalAlgo.allCases.count
                    settings.normalAlgo = NormalAlgo(rawValue: next) ?? .hardwareIsp
                    showToast("Capture Engine: \(settings.normalAlgo.label)")
                } label: {
                    HStack(spacing: 5) {
                        Text(settings.normalAlgo.shortTag)
                            .font(.system(size: 9.5, weight: .black))
                            .foregroundColor(settings.normalAlgo == .processZero ? XPanTheme.amber : XPanTheme.orange)
                        Text("· \(camera.sceneTier.label)")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.white.opacity(0.8))
                        Text("· \(camera.isAeAfLocked ? "LOCK" : (camera.isTapFocusActive ? "AF-S" : "AF-C"))")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(camera.isAeAfLocked ? XPanTheme.amber : (camera.isTapFocusActive ? XPanTheme.orange : Color(red: 0.486, green: 1.0, blue: 0.541)))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.58))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                // Live Background Processing Queue Pill (visible while photos are developing/saving in background)
                if camera.processingQueueCount > 0 && !camera.isCapturing {
                    HStack(spacing: 5) {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: XPanTheme.amber))
                            .scaleEffect(0.62)
                            .frame(width: 11, height: 11)
                        Text(camera.processingQueueCount == 1 ? "SAVING" : "QUEUE · \(camera.processingQueueCount)")
                            .font(.system(size: 9.5, weight: .black, design: .monospaced))
                            .foregroundColor(XPanTheme.amber)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.72))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(XPanTheme.amber.opacity(0.45), lineWidth: 0.8))
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }

                // AE/AF LOCK Interactive Unlock Pill (tapping resumes AF-C immediately)
                if camera.isAeAfLocked {
                    Button {
                        camera.resumeContinuousAF()
                        focusPoint = nil
                        AudioHapticsEngine.shared.hapticLight()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 9.5))
                            Text("AE/AF LOCK")
                                .font(.system(size: 10, weight: .black))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(XPanTheme.amber)
                        .clipShape(Capsule())
                    }
                }

                // Macro Mode Active Indicator Pill
                if camera.macroModeEnabled {
                    Button {
                        camera.toggleMacroMode()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "camera.macro")
                                .font(.system(size: 10, weight: .bold))
                            Text("MACRO")
                                .font(.system(size: 9.5, weight: .black))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(XPanTheme.amber)
                        .clipShape(Capsule())
                    }
                }

                // Night duration pill (3s/5s/8s/10s)
                if activeMode == .night {
                    Button {
                        AudioHapticsEngine.shared.playFilterTick()
                        settings.cycleNightDuration()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "moon.fill")
                                .font(.system(size: 10))
                            Text("\(settings.nightSeconds)s")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(XPanTheme.amber)
                        .clipShape(Capsule())
                    }
                }

                // Long Exposure duration pill (BULB/2s/4s/8s/15s/30s); sub-mode submenu sits on the lens bar below
                if activeMode == .longExp && !camera.isCapturing {
                    Button {
                        AudioHapticsEngine.shared.playFilterTick()
                        settings.cycleLongExpDuration()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "timer")
                                .font(.system(size: 9.5, weight: .bold))
                            Text(settings.longExpSeconds == 0 ? "BULB" : "\(settings.longExpSeconds)s")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(XPanTheme.amber)
                        .clipShape(Capsule())
                    }
                }

                // Self-Timer countdown pill
                if selfTimerEnabled {
                    Text(String(format: "%.2fs", selfTimerRunning ? selfTimerCountdown : selfTimerWindSec))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(XPanTheme.introRed.opacity(0.88))
                        .clipShape(Capsule())
                }

                // Double exposure ghost indicator
                if activeMode == .doubleExp && camera.doubleExpFirstShot != nil {
                    Button {
                        camera.clearDoubleExposure()
                    } label: {
                        HStack(spacing: 4) {
                            Text("2× SHOT 2")
                                .font(.system(size: 10, weight: .bold))
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(XPanTheme.orange)
                        .clipShape(Capsule())
                    }
                }

                Spacer()

                // Active Frame indicator badge
                if settings.autoFrame && settings.frameStyle != .none {
                    Button { showFramePicker = true } label: {
                        Text(settings.frameStyle.shortTag)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.16))
                            .clipShape(Capsule())
                    }
                    .padding(.trailing, 12)
                }
            }

            // Dedicated Sub-Mode Switcher for HQ / HQ RAW / Ultra Pixel so each is distinct and 1-tap selectable!
            if (activeMode == .hq || activeMode == .hqRaw || activeMode == .up) && !camera.isCapturing {
                HStack(spacing: 4) {
                    hqSubModePill("HQ", detail: "Multi-Frame", mode: .hq)
                    hqSubModePill("HQ RAW", detail: camera.rawAvailableOnActiveLens ? "16-bit DNG" : "No RAW", mode: .hqRaw)
                    hqSubModePill("ULTRA PIXEL", detail: camera.activeMaxPhotoMP >= 40 ? "\(camera.activeMaxPhotoMP)MP" : "2× SR", mode: .up)
                }
                .padding(3)
                .background(Color.black.opacity(0.70))
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1).allowsHitTesting(false))
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
        }
    }

    private func hqSubModePill(_ title: String, detail: String, mode: CaptureMode) -> some View {
        let sel = (activeMode == mode)
        return Button {
            AudioHapticsEngine.shared.playFilterTick()
            activeMode = mode
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 10.5, weight: .black))
                Text(detail)
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(sel ? 0.85 : 0.55)
            }
            .fixedSize(horizontal: true, vertical: true)
            .foregroundColor(sel ? .black : .white.opacity(0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .background(sel ? XPanTheme.orange : Color.white.opacity(0.001))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(SubModePillButtonStyle())
        .contentShape(Capsule())
    }

    // MARK: - 3. Viewfinder Stage (3:4 Portrait or 65:24 XPAN Strip + Overlays)

    private func viewfinderStage(availW: CGFloat, availH: CGFloat) -> some View {
        let vfSize = computeViewfinderSize(body: settings.body, availW: availW, availH: availH)

        return ZStack {
            // Live Metal Viewfinder
            ZStack {
                if camera.permissionDenied {
                    VStack(spacing: 12) {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 36))
                            .foregroundColor(XPanTheme.orange)
                        Text("Camera Access Required")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                        Text("Enable camera access in iOS Settings, or tap Photos Lab to grade gallery photos.")
                            .font(.system(size: 12.5))
                            .foregroundColor(.gray)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button("Open Auri Lab") { showPhotoLab = true }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(XPanTheme.orange)
                            .clipShape(Capsule())
                    }
                } else {
                    CameraPreviewRepresentable(previewView: camera.previewView)
                        .blur(radius: camera.lensZoomBlurActive ? 14 : 0)
                        .scaleEffect(camera.lensZoomBlurActive ? 1.06 : 1.0)
                        .animation(.easeOut(duration: 0.16), value: camera.lensZoomBlurActive)
                }

                // Double Exposure 50% Ghost Overlay (oriented to portrait screen so landscape Shot 1 aligns 1:1!)
                if activeMode == .doubleExp, let first = camera.doubleExpFirstShot {
                    let displayGhost: UIImage = {
                        if camera.doubleExpFirstOrientation != .portrait, let cg = first.cgImage {
                            return UIImage(cgImage: cg, scale: 1.0, orientation: camera.doubleExpFirstOrientation.uprightToPortraitScreenUIImageOrientation)
                        }
                        return first
                    }()
                    Image(uiImage: displayGhost)
                        .resizable()
                        .scaledToFill()
                        .opacity(0.48)
                        .allowsHitTesting(false)
                }

                // Long Exposure live accumulating preview
                if activeMode == .longExp && camera.isCapturing, let liveLE = camera.longExpPreviewImage {
                    Image(uiImage: liveLE)
                        .resizable()
                        .scaledToFill()
                        .allowsHitTesting(false)
                    VStack {
                        HStack(spacing: 6) {
                            Circle().fill(Color.red).frame(width: 8, height: 8)
                            let timeStr = camera.longExpTargetSec > 0
                                ? String(format: "%.1fs / %.0fs", camera.longExpElapsedSec, camera.longExpTargetSec)
                                : String(format: "%02d:%02d", Int(camera.longExpElapsedSec) / 60, Int(camera.longExpElapsedSec) % 60)
                            Text("\(settings.longExpMode.label) · \(timeStr) · \(camera.longExpFramesCount)f")
                                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.red.opacity(0.84))
                        .clipShape(Capsule())
                        .padding(.top, 12)
                        Spacer()
                        Text(camera.levelState.isTripodSteady ? "Tripod Locked · Tap shutter to finish early" : "Handheld Stabilized · Tap shutter to finish")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.88))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Capsule())
                            .padding(.bottom, 12)
                    }
                }

                // 3x3 Rule of Thirds Grid
                if settings.showGrid && !camera.isCapturing {
                    GridOverlay3x3()
                }

                // Dual-Axis Electronic Spirit Level (isolated state observer -> zero parent re-renders!)
                if settings.showLevel && !camera.isCapturing {
                    SpiritLevelOverlay(levelState: camera.levelState)
                }

                // Focus Reticle (White focusing -> Green real hardware lock -> Amber AE/AF LOCK)
                if let pt = focusPoint {
                    FocusReticleView(
                        locked: camera.tapFocusSettled,
                        isAeAfLocked: camera.isAeAfLocked,
                        dimmed: focusDimmed && !camera.isAeAfLocked
                    )
                    .position(pt)
                }

                // In-Camera Cutscenes: Film Develop (never shown during burst), HQ Multi-Frame, LUNA Night, Curtain, Lens Shutter
                if !camera.isBurstCapturing && camera.developPhase > 0, let fr = camera.frozenFrame {
                    FilmDevelopOverlay(image: fr, phase: camera.developPhase)
                }

                if camera.isCapturing && (activeMode == .hq || activeMode == .hqRaw || activeMode == .up) {
                    HqCaptureOverlay(
                        isXPan: settings.body.isXPan,
                        captured: camera.hqFramesCaptured,
                        total: camera.hqTargetFrames,
                        progress: camera.captureProgress,
                        stageLabel: camera.captureStageLabel
                    )
                }

                if camera.isCapturing && activeMode == .night {
                    LunaNightOverlay(
                        remainingSec: camera.nightRemainingSec,
                        totalSec: Double(settings.nightSeconds),
                        framesCount: camera.nightFramesCount,
                        isTripod: camera.levelState.isTripodSteady,
                        stageLabel: camera.captureStageLabel
                    )
                }

                // Curtain Flash Overlay
                Color(red: 0.015, green: 0.015, blue: 0.015)
                    .opacity(curtainAlpha)
                    .allowsHitTesting(false)

                // Mechanical Lens Shutter Curtain
                if camera.lensCurtainClosed {
                    Color(red: 0.02, green: 0.02, blue: 0.02)
                        .transition(.move(edge: .top))
                }

                // Native Tap-to-Focus + Tap-and-Hold AE/AF LOCK Gesture Catcher (sits behind right-edge EV slider!)
                ViewfinderTouchOverlay(
                    onTap: { pt in
                        handleViewfinderTap(at: pt, in: vfSize)
                    },
                    onLongPress: { pt in
                        handleViewfinderLongPress(at: pt, in: vfSize)
                    }
                )

                // Floating Right-Edge Vertical EV Slider
                HStack {
                    Spacer()
                    VerticalEVSlider(ev: $manualParams.ev)
                        .frame(width: 48, height: min(168, vfSize.height * 0.65))
                        .padding(.trailing, 6)
                }

                // Zoom Readout HUD pill (shows live zoom, focal mm & active physical lens UW/WIDE/TELE)
                if showZoomHud {
                    VStack {
                        Spacer()
                        HStack(spacing: 6) {
                            Text(String(format: "%.1f× · %dmm", camera.currentZoom, camera.currentFocalMM))
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                            Text(camera.activePhysicalLensTag)
                                .font(.system(size: 9.5, weight: .black))
                                .foregroundColor(.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(camera.activePhysicalLensTag == "TELE" ? XPanTheme.amber : XPanTheme.orange)
                                .clipShape(Capsule())
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.72))
                        .clipShape(Capsule())
                        .padding(.bottom, 12)
                    }
                    .transition(.opacity)
                }
            }
            .frame(width: vfSize.width, height: vfSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.white.opacity(settings.body.isXPan ? 0.22 : 0.08), lineWidth: 1)
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { scale in
                        let target = pinchBaseZoom * scale
                        camera.setContinuousZoom(target)
                        revealZoomHud()
                    }
                    .onEnded { _ in
                        pinchBaseZoom = camera.currentZoom
                    }
            )
        }
    }

    private func computeViewfinderSize(body: CaptureBody, availW: CGFloat, availH: CGFloat) -> CGSize {
        switch body {
        case .xpan:
            // Rotate 90° for framing: vertical 24:65 strip uses the FULL long side of the sensor!
            // Hold phone horizontally to compose wide 65:24 panoramic across the full height of the viewfinder stage.
            let h = availH - 8
            let w = min(h * (24.0 / 65.0), availW - 8)
            let adjH = min(h, w * (65.0 / 24.0))
            return CGSize(width: w, height: adjH)
        case .photo43:
            let w = availW
            let h = min(w * (4.0 / 3.0), availH)
            return CGSize(width: min(w, h * 0.75), height: h)
        case .ratio32:
            let w = availW
            let h = min(w * 1.5, availH)
            return CGSize(width: min(w, h / 1.5), height: h)
        case .ratio169:
            let w = availW
            let h = min(w * (16.0 / 9.0), availH)
            return CGSize(width: min(w, h * (9.0 / 16.0)), height: h)
        case .ratio11:
            let side = min(availW - 8, availH - 8)
            return CGSize(width: side, height: side)
        }
    }

    // MARK: - 4. Bottom Control Dock (Lens Pills · Shutter Row · 6-Tab Mode Strip)

    private func bottomDock(w: CGFloat, botPad: CGFloat) -> some View {
        VStack(spacing: 0) {
            // A. iPhone-Style Lens Bar + Floating Curved Semicircle Arc Zoom Wheel (plus Long Exp submenu beside flip camera!)
            let showLongExpMenu = (activeMode == .longExp)
            HStack(alignment: .bottom, spacing: 8) {
                IPhoneZoomControlBar(
                    stops: camera.lensStops,
                    activeIndex: camera.activeLensIndex,
                    currentZoom: camera.currentZoom,
                    minZoom: camera.macroModeEnabled ? 0.5 : camera.minDisplayZoom,
                    maxZoom: camera.macroModeEnabled ? 3.0 : camera.maxDisplayZoom,
                    focalMM: camera.currentFocalMM,
                    physicalLensTag: camera.activePhysicalLensTag,
                    isFrontCamera: camera.isFrontCamera,
                    hasMacro: camera.hasUltraWideMacro,
                    macroEnabled: camera.macroModeEnabled,
                    compactLayout: showLongExpMenu || isPhotoMode,
                    expanded: $zoomDialExpanded,
                    onSelectStop: { idx in
                        AudioHapticsEngine.shared.playFilterTick()
                        camera.selectLens(index: idx)
                        if idx < camera.lensStops.count {
                            pinchBaseZoom = camera.lensStops[idx].displayZoom
                        }
                        revealZoomHud()
                    },
                    onContinuousZoom: { z in
                        camera.setContinuousZoom(z)
                        pinchBaseZoom = z
                        revealZoomHud()
                        scheduleZoomDialCollapse()
                    },
                    onInteractionActive: {
                        cancelZoomDialCollapse()
                    },
                    onInteractionEnded: {
                        scheduleZoomDialCollapse()
                    },
                    onToggleMacro: {
                        camera.toggleMacroMode()
                        revealZoomHud()
                    },
                    onFlipCamera: {
                        camera.toggleFrontBack()
                    }
                )

                if showLongExpMenu {
                    longExpModeMenuButton
                        .opacity(zoomDialExpanded ? 0.01 : (camera.isCapturing ? 0.45 : 1.0))
                        .disabled(zoomDialExpanded || camera.isCapturing)
                        .allowsHitTesting(!zoomDialExpanded && !camera.isCapturing)
                } else if isPhotoMode {
                    ApertureDockButton(params: aperture.params) {
                        AudioHapticsEngine.shared.playFilterTick()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            closeOtherSheets(except: .aperture)
                            showApertureSheet.toggle()
                        }
                    }
                    .opacity(zoomDialExpanded ? 0.01 : 1.0)
                    .allowsHitTesting(!zoomDialExpanded)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .bottom)
            .frame(height: 54, alignment: .bottom)
            .zIndex(15)

            // B. Shutter Row (Gallery Thumb · Orange Shutter / Timer Lever · Filter Badge)
            HStack {
                // Left: Circular Gallery Thumbnail -> Photo Lab & Frame Review
                Button {
                    showPhotoLab = true
                } label: {
                    ZStack {
                        if let thumb = camera.lastSavedThumbnail ?? library.latestThumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 52, height: 52)
                                .clipShape(Circle())
                        } else {
                            Circle()
                                .fill(Color(white: 0.14))
                                .frame(width: 52, height: 52)
                                .overlay(
                                    Image(systemName: "photo.on.rectangle")
                                        .font(.system(size: 19))
                                        .foregroundColor(.white.opacity(0.72))
                                )
                        }
                        if camera.isCapturing {
                            Circle()
                                .fill(Color.black.opacity(0.55))
                                .frame(width: 52, height: 52)
                            Text("\(Int(camera.captureProgress * 100))%")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(XPanTheme.orange)
                        } else if camera.processingQueueCount > 0 {
                            Circle()
                                .fill(Color.black.opacity(0.38))
                                .frame(width: 52, height: 52)
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: XPanTheme.amber))
                                .scaleEffect(0.82)
                        }
                    }
                    .overlay(
                        Circle().stroke(
                            camera.processingQueueCount > 0 ? XPanTheme.amber : Color.white.opacity(0.80),
                            lineWidth: camera.processingQueueCount > 0 ? 2.4 : 2
                        )
                    )
                    .overlay(alignment: .topTrailing) {
                        if camera.processingQueueCount > 0 {
                            Text("\(camera.processingQueueCount)")
                                .font(.system(size: 10, weight: .black, design: .monospaced))
                                .foregroundColor(.black)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(XPanTheme.amber)
                                .clipShape(Capsule())
                                .offset(x: 5, y: -4)
                        }
                    }
                    .scaleEffect(thumbScale)
                }
                .frame(width: w * 0.28)

                Spacer()

                // Center: Glossy Orange Shutter OR Mechanical Film Self-Timer Lever
                if selfTimerEnabled {
                    MechanicalTimerLeverButton(
                        windSeconds: $selfTimerWindSec,
                        isRunning: selfTimerRunning,
                        onStart: { startSelfTimerCountdown() }
                    )
                } else {
                    shutterOrbButton
                }

                Spacer()

                // Right: Classic Filter Badge Button (opens Filter + 2D Palette bottom sheet)
                Button {
                    AudioHapticsEngine.shared.playFilterTick()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        closeOtherSheets(except: .filter)
                        filterSheetLutOnly = false
                        showFilterSheet.toggle()
                    }
                } label: {
                    VStack(spacing: 3) {
                        Capsule()
                            .fill(LinearGradient(colors: [XPanTheme.orange, XPanTheme.amber], startPoint: .leading, endPoint: .trailing))
                            .frame(width: 52, height: 2.2)
                        Text(activeFilterEntry.name)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .padding(.horizontal, 6)
                        Capsule()
                            .fill(LinearGradient(colors: [XPanTheme.orange, XPanTheme.amber], startPoint: .leading, endPoint: .trailing))
                            .frame(width: 52, height: 2.2)
                    }
                    .frame(width: 94, height: 48)
                    .background(Color(red: 0.055, green: 0.055, blue: 0.063))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(white: 0.24), lineWidth: 1))
                }
                .frame(width: w * 0.28)
            }
            .frame(height: 88)

            // C. Bottom 6-Tab GCam Mode Strip (fixed, centered — non-scrollable)
            let compactTabs = w < 390
            HStack(spacing: compactTabs ? 2 : 3) {
                modeTabButton("XPAN", active: settings.body == .xpan && isStandardMode, compact: compactTabs) {
                    selectGCamTab(body: .xpan, mode: .normal)
                }
                modeTabButton("PHOTO", active: !settings.body.isXPan && isStandardMode, compact: compactTabs) {
                    let targetPhotoBody = settings.body.isXPan ? settings.lastPhotoBody : settings.body
                    selectGCamTab(body: targetPhotoBody, mode: .normal)
                }
                modeTabButton("HQ", active: activeMode == .hq || activeMode == .hqRaw || activeMode == .up, compact: compactTabs) {
                    if activeMode == .hq || activeMode == .hqRaw || activeMode == .up {
                        // Return to normal on second tap
                        selectGCamTab(body: settings.body, mode: activeMode)
                    } else {
                        selectGCamTab(body: settings.body, mode: .hq)
                    }
                }
                modeTabButton("NIGHT", active: activeMode == .night, compact: compactTabs) {
                    selectGCamTab(body: settings.body, mode: .night)
                }
                modeTabButton("LONG EXP", active: activeMode == .longExp, compact: compactTabs) {
                    selectGCamTab(body: settings.body, mode: .longExp)
                }
                modeTabButton("MORE ▾", active: showMoreSheet || activeMode == .doubleExp || activeMode == .fast, compact: compactTabs) {
                    AudioHapticsEngine.shared.playFilterTick()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        closeOtherSheets(except: .more)
                        showMoreSheet.toggle()
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .center)
            .frame(height: 44)
            .padding(.bottom, botPad + 4)
        }
    }

    private var isStandardMode: Bool {
        activeMode == .normal || activeMode == .fast
    }

    /// LiDAR only runs for the aperture effect, and never when the user wants RAW files (the LiDAR camera may not offer them).
    private var wantsLiDAR: Bool {
        isPhotoMode && aperture.params.enabled && settings.normalAlgo == .hardwareIsp && !settings.saveRawDng
    }

    /// The PHOTO tab: standard capture at a non-XPan aspect ratio.
    private var isPhotoMode: Bool {
        isStandardMode && !settings.body.isXPan
    }

    /// Native pop-up submenu for all 6 Ambilight Long Exposure modes, placed right next to the flip camera button.
    private var longExpModeMenuButton: some View {
        Menu {
            ForEach(LongExposureMode.allCases) { leMode in
                Button {
                    AudioHapticsEngine.shared.playFilterTick()
                    let prevDefault = settings.longExpMode.defaultDurationSec
                    settings.longExpMode = leMode
                    // L2: Preserve BULB (0) and any user-chosen custom duration when switching Long Exposure sub-modes;
                    // only auto-update duration when switching away from a timed mode's default!
                    if settings.longExpSeconds != 0 && settings.longExpSeconds == prevDefault {
                        settings.longExpSeconds = leMode.defaultDurationSec
                    }
                    showToast("Long Exposure: \(leMode.fullTitle)")
                } label: {
                    if settings.longExpMode == leMode {
                        Label("\(leMode.fullTitle) · \(leMode.shortDetail)", systemImage: "checkmark")
                    } else {
                        Label("\(leMode.fullTitle) · \(leMode.shortDetail)", systemImage: leMode.iconName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: settings.longExpMode.iconName)
                    .font(.system(size: 11, weight: .bold))
                Text(settings.longExpMode.label)
                    .font(.system(size: 11, weight: .black))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .opacity(0.85)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 11)
            .frame(height: 42)
            .background(
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [XPanTheme.orange, Color(red: 0.89, green: 0.36, blue: 0.05)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
            )
            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1).allowsHitTesting(false))
            .contentShape(Capsule())
        }
    }

    private var shutterStopsCapture: Bool {
        camera.isCapturing && (activeMode == .night || activeMode == .longExp)
    }

    /// Volume buttons only act as a shutter while the camera itself is on screen.
    private var captureButtonsEnabled: Bool {
        settings.volumeShutter && !showSettings && !showPhotoLab && !showFramePicker
            && !showFilterLibrary && !showCubeImporter && !showSavePresetPrompt
    }

    /// Shared by the on-screen shutter and the volume buttons.
    private func shutterDown() {
        guard !shutterPressed else { return }
        shutterPressed = true
        burstTriggeredThisPress = false
        stopTriggeredOnDown = false
        burstArmWork?.cancel()
        if shutterStopsCapture {
            // Fire early-stop IMMEDIATELY on touch-down for instant Night / Long Exp responsiveness!
            stopTriggeredOnDown = true
            camera.triggerCapture(mode: activeMode)
        } else if (activeMode == .normal || activeMode == .fast) && !camera.isCapturing {
            let work = DispatchWorkItem {
                if shutterPressed {
                    burstTriggeredThisPress = true
                    camera.startBurstCapture(mode: activeMode)
                }
            }
            burstArmWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)
        }
    }

    private func shutterUp(cancelled: Bool = false) {
        guard shutterPressed else { return }
        burstArmWork?.cancel()
        burstArmWork = nil
        shutterPressed = false
        if stopTriggeredOnDown {
            stopTriggeredOnDown = false
        } else if burstTriggeredThisPress {
            burstTriggeredThisPress = false
            camera.stopBurstCapture()
        } else if !cancelled {
            camera.triggerCapture(mode: activeMode)
        }
    }

    private var shutterOrbButton: some View {
        let isStopAction = shutterStopsCapture
        return ZStack {
            Circle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 76, height: 76)
                .overlay(
                    Circle().stroke(
                        camera.isBurstCapturing ? XPanTheme.amber : Color.white.opacity(0.32),
                        lineWidth: camera.isBurstCapturing ? 2.8 : 2
                    )
                )

            if isStopAction {
                RoundedRectangle(cornerRadius: 8)
                    .fill(XPanTheme.introRed)
                    .frame(width: 28, height: 28)
            } else {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 1.0, green: 0.690, blue: 0.290),
                                Color(red: 0.976, green: 0.541, blue: 0.106),
                                Color(red: 0.918, green: 0.416, blue: 0.024)
                            ],
                            center: UnitPoint(x: 0.35, y: 0.28),
                            startRadius: 4,
                            endRadius: 34
                        )
                    )
                    .frame(width: 62, height: 62)
                    .shadow(color: XPanTheme.orange.opacity(0.50), radius: 10, y: 2)

                if camera.isBurstCapturing && camera.burstShotCount > 0 {
                    Text("\(camera.burstShotCount)")
                        .font(.system(size: 20, weight: .black, design: .monospaced))
                        .foregroundColor(.black.opacity(0.88))
                }
            }
        }
        .scaleEffect((shutterPressed || (camera.isCapturing && !isStopAction)) ? 0.88 : 1.0)
        .animation(.easeOut(duration: 0.11), value: shutterPressed)
        .animation(.easeOut(duration: 0.12), value: camera.isCapturing)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in shutterDown() }
                .onEnded { _ in shutterUp() }
        )
    }

    private func modeTabButton(_ label: String, active: Bool, compact: Bool = false, action: @escaping () -> Void) -> some View {
        let fontSize: CGFloat = compact ? 10.5 : 11.0
        let hPad: CGFloat = compact ? 7.5 : 9.0
        return Button(action: action) {
            Text(label)
                .font(.system(size: fontSize, weight: active ? .bold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundColor(active ? .white : Color.white.opacity(0.66))
                .padding(.horizontal, hPad)
                .padding(.vertical, 8)
                .background(active ? Color(red: 0.157, green: 0.157, blue: 0.180) : Color.white.opacity(0.001))
                .overlay(
                    Capsule()
                        .stroke(active ? Color.white.opacity(0.40) : Color.clear, lineWidth: 1.1)
                        .allowsHitTesting(false)
                )
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(SubModePillButtonStyle())
        .contentShape(Capsule())
    }

    // MARK: - 5. Compact Top-5 Quick Filter & 2D Palette Sheet (Full 251-Look Browser in Library Submenu!)

    private func filterAndPaletteSheet(h: CGFloat) -> some View {
        let top5 = catalog.top5Entries(for: settings.pinnedFavorites)
        let activeEntry = activeFilterEntry
        let activeOutsideTop5 = (activeEntry.key != "original" && !top5.contains(where: { $0.key == activeEntry.key }))

        return VStack(spacing: 11) {
            // Grab handle
            Capsule()
                .fill(Color.white.opacity(0.28))
                .frame(width: 40, height: 4)
                .padding(.top, 8)

            // Clean Leica Header: Active Look + "All Looks ›" Library Submenu trigger
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(activeEntry.name)
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        if let badge = FilterLibrarySheet.badge(for: activeEntry) {
                            Text(badge)
                                .font(.system(size: 9, weight: .black))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(activeEntry.isLunaAi ? XPanTheme.leicaRed : Color.white.opacity(0.16))
                                .clipShape(Capsule())
                        }
                    }
                    Text(FilterLibrarySheet.subtitle(for: activeEntry))
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.55))
                        .lineLimit(1)
                }
                Spacer()

                Button {
                    AudioHapticsEngine.shared.playFilterTick()
                    libraryInitialCollection = nil
                    showFilterSheet = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        showFilterLibrary = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.2x2.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("All Looks")
                            .font(.system(size: 11.5, weight: .bold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6.5)
                    .background(XPanTheme.orange)
                    .clipShape(Capsule())
                }

                Button {
                    withAnimation { showFilterSheet = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Circle())
                }
            }
            .padding(.horizontal, 16)

            // Always-Accessible Top 5 Favorites Strip (+ Original + Current if outside Top 5)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    // Original tile
                    quickFilterCard(
                        title: "Original",
                        tag: "RAW",
                        accent: .white.opacity(0.55),
                        isSelected: settings.filterKey == "original",
                        isPinned: false,
                        showPinAction: false,
                        onTap: {
                            AudioHapticsEngine.shared.playFilterTick()
                            settings.filterKey = "original"
                        },
                        onPin: {}
                    )

                    // If user picked a look from the Library Submenu that isn't in Top 5 yet, show it right here with a 1-tap ★ Pin!
                    if activeOutsideTop5 {
                        quickFilterCard(
                            title: activeEntry.name,
                            tag: FilterLibrarySheet.badge(for: activeEntry) ?? "ACTIVE",
                            accent: FilterLibrarySheet.accent(for: activeEntry),
                            isSelected: true,
                            isPinned: false,
                            showPinAction: true,
                            onTap: {},
                            onPin: {
                                AudioHapticsEngine.shared.hapticSelection()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    settings.togglePinFavorite(activeEntry.key)
                                }
                                showToast("Pinned \(activeEntry.name) to Top 5")
                            }
                        )
                    }

                    // User's Top 5 Favorites
                    ForEach(top5) { entry in
                        quickFilterCard(
                            title: entry.name,
                            tag: FilterLibrarySheet.badge(for: entry) ?? entry.cat.prefix(6).uppercased(),
                            accent: FilterLibrarySheet.accent(for: entry),
                            isSelected: settings.filterKey == entry.key,
                            isPinned: true,
                            showPinAction: false,
                            onTap: {
                                AudioHapticsEngine.shared.playFilterTick()
                                settings.filterKey = entry.key
                            },
                            onPin: {}
                        )
                    }

                    // Trailing "Browse All" card
                    Button {
                        AudioHapticsEngine.shared.playFilterTick()
                        libraryInitialCollection = nil
                        showFilterSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            showFilterLibrary = true
                        }
                    } label: {
                        VStack(spacing: 5) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(XPanTheme.orange)
                            Text("Browse\n\(catalog.all().count)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                        }
                        .frame(width: 72, height: 64)
                        .background(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13)
                                .stroke(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
            }

            // 2D Tone × Color Palette Pad (compact live sculpt)
            PalettePad2D(palette: $palette, accentColor: accentForFilter(activeEntry))
                .frame(height: 92)
                .padding(.horizontal, 16)

            // Strength Slider
            HStack(spacing: 10) {
                Text("STRENGTH")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white.opacity(0.65))
                Slider(value: $settings.filterStrength, in: 0...1)
                    .tint(XPanTheme.orange)
                    .disabled(settings.filterKey == "original")
                Text("\(Int(settings.filterStrength * 100))%")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .frame(width: 38, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(
                colors: [Color(red: 0.10, green: 0.10, blue: 0.12).opacity(0.97), Color(red: 0.06, green: 0.06, blue: 0.07).opacity(0.99)],
                startPoint: .top, endPoint: .bottom
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(Color.white.opacity(0.10), lineWidth: 1))
    }

    private func quickFilterCard(
        title: String,
        tag: String,
        accent: Color,
        isSelected: Bool,
        isPinned: Bool,
        showPinAction: Bool,
        onTap: @escaping () -> Void,
        onPin: @escaping () -> Void
    ) -> some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(accent)
                        .frame(width: 14, height: 3.5)
                    Spacer()
                    if showPinAction {
                        Button(action: onPin) {
                            Image(systemName: "star")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundColor(XPanTheme.amber)
                        }
                        .buttonStyle(.plain)
                    } else if isPinned {
                        Image(systemName: "star.fill")
                            .font(.system(size: 8.5))
                            .foregroundColor(XPanTheme.amber.opacity(0.85))
                    }
                }
                Spacer(minLength: 0)
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .bold : .semibold))
                    .foregroundColor(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                Text(tag)
                    .font(.system(size: 8.5, weight: .black))
                    .tracking(0.5)
                    .foregroundColor(isSelected ? XPanTheme.orange : .white.opacity(0.45))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(width: 96, height: 64, alignment: .topLeading)
            .background(isSelected ? XPanTheme.orange.opacity(0.20) : Color.white.opacity(0.07))
            .overlay(
                RoundedRectangle(cornerRadius: 13)
                    .stroke(isSelected ? XPanTheme.orange : Color.white.opacity(0.12), lineWidth: isSelected ? 1.5 : 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 13))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 6. Pro Manual & Color Adjustment Sheet (56% H)

    private func proManualSheet(h: CGFloat) -> some View {
        VStack(spacing: 10) {
            Capsule()
                .fill(Color.white.opacity(0.28))
                .frame(width: 40, height: 4)
                .padding(.top, 8)

            HStack {
                Text("Pro Manual & Color")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
                Button("Reset") {
                    manualParams = ManualCamParams()
                    adjust = ColorAdjust()
                    palette = PaletteSelection()
                    AudioHapticsEngine.shared.playFilterTick()
                }
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(XPanTheme.orange)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.08))
                .clipShape(Capsule())

                Button {
                    withAnimation { showProSheet = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                }
            }
            .padding(.horizontal, 16)

            // Save current setup as Custom Filter
            Button {
                newPresetName = "\(activeFilterEntry.name) Custom"
                showSavePresetPrompt = true
            } label: {
                Text("+ Save as Custom Filter")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(XPanTheme.orange)
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("CAMERA EXPOSURE & OPTICS")
                        .font(.system(size: 10.5, weight: .bold))
                        .tracking(1.6)
                        .foregroundColor(XPanTheme.orange)

                    // EV Bias
                    proSliderRow("EV", value: Binding(get: { Double(manualParams.ev) }, set: { manualParams.ev = Float($0) }), range: -3...3, display: String(format: "%+.1f", manualParams.ev))

                    // Shutter Speed pills
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Shutter: \(ManualCamParams.shutterSpeeds[manualParams.shutterIndex].label)")
                            .font(.system(size: 11.5, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(ManualCamParams.shutterSpeeds.enumerated()), id: \.offset) { idx, item in
                                    proPill(item.label, active: manualParams.shutterIndex == idx) {
                                        manualParams.shutterIndex = idx
                                    }
                                }
                            }
                        }
                    }

                    // ISO pills
                    VStack(alignment: .leading, spacing: 5) {
                        Text("ISO: \(ManualCamParams.isoSteps[manualParams.isoIndex].label)")
                            .font(.system(size: 11.5, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(ManualCamParams.isoSteps.enumerated()), id: \.offset) { idx, item in
                                    proPill(item.label, active: manualParams.isoIndex == idx) {
                                        manualParams.isoIndex = idx
                                    }
                                }
                            }
                        }
                    }

                    // WB Presets
                    VStack(alignment: .leading, spacing: 5) {
                        Text("White Balance: \(ManualCamParams.wbPresets[manualParams.wbPreset].label)")
                            .font(.system(size: 11.5, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(ManualCamParams.wbPresets.enumerated()), id: \.offset) { idx, item in
                                    proPill(item.label, active: manualParams.wbPreset == idx) {
                                        manualParams.wbPreset = idx
                                    }
                                }
                            }
                        }
                    }

                    // Manual Focus
                    HStack {
                        proPill("AF", active: manualParams.manualFocus < 0) {
                            manualParams.manualFocus = -1
                        }
                        Slider(
                            value: Binding(
                                get: { Double(max(0, manualParams.manualFocus)) },
                                set: { manualParams.manualFocus = Float($0) }
                            ),
                            in: 0...1
                        )
                        .tint(XPanTheme.orange)
                        Text(manualParams.manualFocus < 0 ? "AUTO" : String(format: "MF %.2f", manualParams.manualFocus))
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(width: 54, alignment: .trailing)
                    }

                    Divider().background(Color.white.opacity(0.14))

                    Text("COLOR & FILM OPTICS")
                        .font(.system(size: 10.5, weight: .bold))
                        .tracking(1.6)
                        .foregroundColor(XPanTheme.orange)

                    proSliderRow("Contrast", value: $adjust.contrast, range: -100...100, display: String(format: "%+.0f", adjust.contrast))
                    proSliderRow("Temp", value: $adjust.temperature, range: -100...100, display: String(format: "%+.0f", adjust.temperature))
                    proSliderRow("Tint", value: $adjust.tint, range: -100...100, display: String(format: "%+.0f", adjust.tint))
                    proSliderRow("Saturation", value: $adjust.saturation, range: -100...100, display: String(format: "%+.0f", adjust.saturation))
                    proSliderRow("Sharpness", value: $adjust.sharpness, range: 0...100, display: String(format: "%.0f", adjust.sharpness))
                    proSliderRow("Vignette +", value: $adjust.vignetteBoost, range: 0...100, display: String(format: "%.0f", adjust.vignetteBoost))
                    proSliderRow("Grain +", value: $adjust.grainBoost, range: 0...100, display: String(format: "%.0f", adjust.grainBoost))
                    proSliderRow("Halation +", value: $adjust.halationBoost, range: 0...100, display: String(format: "%.0f", adjust.halationBoost))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 22)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: h * 0.58)
        .background(Color(red: 0.067, green: 0.067, blue: 0.075).opacity(0.98))
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.white.opacity(0.10), lineWidth: 1))
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    private func proSliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, display: String) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.82))
                .frame(width: 72, alignment: .leading)
            Slider(value: value, in: range)
                .tint(XPanTheme.orange)
            Text(display)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
                .frame(width: 44, alignment: .trailing)
        }
    }

    private func proPill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            AudioHapticsEngine.shared.playFilterTick()
            action()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: active ? .bold : .medium))
                .foregroundColor(active ? .black : .white.opacity(0.8))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(active ? XPanTheme.orange : Color.white.opacity(0.09))
                .clipShape(Capsule())
        }
    }

    // MARK: - 7. Quick Settings ("More") Simplified 3-Column Sheet

    private func quickMenuSheet() -> some View {
        let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
        return VStack(spacing: 14) {
            Capsule()
                .fill(Color.white.opacity(0.30))
                .frame(width: 40, height: 4)
                .padding(.top, 10)

            LazyVGrid(columns: cols, spacing: 14) {
                menuDisc("Engine", subtitle: settings.normalAlgo.shortTag, icon: "cpu", active: settings.normalAlgo != .hardwareIsp, accent: XPanTheme.amber) {
                    let next = (settings.normalAlgo.rawValue + 1) % NormalAlgo.allCases.count
                    settings.normalAlgo = NormalAlgo(rawValue: next) ?? .hardwareIsp
                    showToast("Capture Engine: \(settings.normalAlgo.label)")
                }
                menuDisc("Fast Mode", subtitle: "ZSL", icon: "hare.fill", active: activeMode == .fast) {
                    toggleMode(.fast)
                }
                menuDisc("Double Exp", subtitle: "2-Shot", icon: "square.on.square", active: activeMode == .doubleExp) {
                    toggleMode(.doubleExp)
                }
                menuDisc("Iro Night", subtitle: "\(settings.nightSeconds)s", icon: "moon.stars.fill", active: activeMode == .night) {
                    toggleMode(.night)
                }
                menuDisc("Self-Timer", subtitle: selfTimerEnabled ? "\(Int(selfTimerWindSec))s" : "Lever", icon: "timer", active: selfTimerEnabled) {
                    selfTimerEnabled.toggle()
                    showMoreSheet = false
                }
                menuDisc("3×3 Grid", subtitle: settings.showGrid ? "On" : "Off", icon: "grid", active: settings.showGrid) {
                    settings.showGrid.toggle()
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 26)
        }
        .background(
            LinearGradient(
                colors: [Color(red: 0.24, green: 0.24, blue: 0.27).opacity(0.96), Color(red: 0.075, green: 0.075, blue: 0.085).opacity(0.99)],
                startPoint: .top, endPoint: .bottom
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 26))
    }

    private func menuDisc(_ title: String, subtitle: String, icon: String, active: Bool, accent: Color = XPanTheme.orange, action: @escaping () -> Void) -> some View {
        Button {
            AudioHapticsEngine.shared.playFilterTick()
            action()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(active ? accent : .white.opacity(0.88))
                    .frame(width: 52, height: 52)
                    .background(Color(red: 0.165, green: 0.165, blue: 0.180))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(active ? accent : Color.white.opacity(0.12), lineWidth: active ? 2 : 1))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white)
                Text(subtitle)
                    .font(.system(size: 9.5))
                    .foregroundColor(active ? accent : .white.opacity(0.50))
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers & Choreography

    private enum SheetKind { case filter, pro, more, aperture }

    private func closeOtherSheets(except keep: SheetKind) {
        if keep != .filter { showFilterSheet = false }
        if keep != .pro { showProSheet = false }
        if keep != .more { showMoreSheet = false }
        if keep != .aperture { showApertureSheet = false }
    }

    private func sheetBackdrop(onTap: @escaping () -> Void) -> some View {
        Color.black.opacity(0.45)
            .ignoresSafeArea()
            .onTapGesture {
                withAnimation(.easeOut(duration: 0.2)) { onTap() }
            }
            .zIndex(19)
    }

    private func selectGCamTab(body: CaptureBody, mode: CaptureMode) {
        AudioHapticsEngine.shared.playFilterTick()
        settings.body = body
        if mode == activeMode && mode != .normal {
            activeMode = .normal
        } else {
            activeMode = mode
            if let splash = mode.splashTitle {
                triggerModeSplash(splash)
            }
        }
    }

    private func toggleMode(_ mode: CaptureMode) {
        activeMode = (activeMode == mode) ? .normal : mode
        showMoreSheet = false
        if activeMode == mode, let splash = mode.splashTitle {
            triggerModeSplash(splash)
        }
    }

    private func triggerModeSplash(_ text: String) {
        withAnimation(.easeIn(duration: 0.18)) { modeSplashText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) {
            withAnimation(.easeOut(duration: 0.28)) { modeSplashText = nil }
        }
    }

    private func triggerCurtainFlash() {
        if camera.isBurstCapturing {
            // Subtle fast shutter blink during continuous burst so live framing stays crystal clear
            curtainAlpha = 0.22
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) {
                withAnimation(.linear(duration: 0.065)) { curtainAlpha = 0 }
            }
        } else {
            curtainAlpha = 0.72
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                withAnimation(.linear(duration: 0.095)) { curtainAlpha = 0 }
            }
        }
    }

    private func bounceThumb() {
        withAnimation(.easeOut(duration: 0.11)) { thumbScale = 1.18 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            withAnimation(.easeInOut(duration: 0.15)) { thumbScale = 1.0 }
        }
    }

    private func handleViewfinderTap(at pt: CGPoint, in size: CGSize) {
        guard !camera.isCapturing else { return }
        focusDimWork?.cancel()
        if camera.isAeAfLocked {
            // Tapping while AE/AF Locked unlocks and resumes continuous AF-C immediately!
            camera.resumeContinuousAF()
            withAnimation(.easeOut(duration: 0.2)) {
                focusPoint = nil
                focusDimmed = false
            }
            AudioHapticsEngine.shared.hapticLight()
            showToast("AF-C Continuous Resumed")
            return
        }
        // Sync manualFocus UI back to AF without triggering a side-channel applyManualParams race!
        if manualParams.manualFocus >= 0 {
            suppressManualParamsSync = true
            manualParams.manualFocus = -1
        }
        focusDimmed = false
        focusPoint = pt
        camera.tapToFocus(at: pt, in: size)
        aperture.setFocus(pt, in: size)
        scheduleFocusReticleDim()
    }

    private func handleViewfinderLongPress(at pt: CGPoint, in size: CGSize) {
        guard !camera.isCapturing else { return }
        focusDimWork?.cancel()
        if manualParams.manualFocus >= 0 {
            suppressManualParamsSync = true
            manualParams.manualFocus = -1
        }
        focusDimmed = false
        focusPoint = pt
        camera.lockAeAf(at: pt, in: size)
        aperture.setFocus(pt, in: size)
        showToast("AE/AF LOCK — Tap screen to unlock")
    }

    /// The tapped point belongs to the old lens' picture.
    private func lensDidChange() {
        focusDimWork?.cancel()
        focusPoint = nil
        focusDimmed = false
        aperture.clearFocus()
        ApertureEngine.shared.resetLiveCaches()
    }

    private func scheduleFocusReticleDim() {
        focusDimWork?.cancel()
        let work = DispatchWorkItem {
            if !camera.isAeAfLocked {
                withAnimation(.easeOut(duration: 0.35)) {
                    focusDimmed = true
                }
            }
        }
        focusDimWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    private func revealZoomHud() {
        withAnimation { showZoomHud = true }
        zoomHudTimer?.invalidate()
        zoomHudTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { _ in
            withAnimation { showZoomHud = false }
        }
    }

    private func cancelZoomDialCollapse() {
        zoomDialCollapseTimer?.invalidate()
        zoomDialCollapseTimer = nil
    }

    private func scheduleZoomDialCollapse() {
        zoomDialCollapseTimer?.invalidate()
        zoomDialCollapseTimer = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: false) { _ in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                zoomDialExpanded = false
            }
        }
    }

    private func startSelfTimerCountdown() {
        guard !selfTimerRunning else {
            stopSelfTimer()
            return
        }
        selfTimerRunning = true
        selfTimerCountdown = max(1.0, selfTimerWindSec)
        AudioHapticsEngine.shared.startSelfTimerSound()
        selfTimerObj?.invalidate()
        selfTimerObj = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            selfTimerCountdown -= 0.05
            if selfTimerCountdown <= 0 {
                timer.invalidate()
                selfTimerObj = nil
                selfTimerRunning = false
                AudioHapticsEngine.shared.stopSelfTimerSound()
                camera.triggerCapture(mode: activeMode)
            }
        }
    }

    private func stopSelfTimer() {
        selfTimerObj?.invalidate()
        selfTimerObj = nil
        selfTimerRunning = false
        AudioHapticsEngine.shared.stopSelfTimerSound()
    }

    private func saveCurrentAsPreset() {
        let trimmed = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = SavedPreset(
            id: UUID().uuidString.prefix(8).lowercased(),
            name: trimmed,
            baseFilterKey: settings.filterKey,
            filterStrength: settings.filterStrength,
            leicaStyle: settings.leicaStyle.rawValue,
            palette: palette,
            adjust: adjust
        )
        catalog.saveUserPreset(preset)
        settings.filterKey = "preset_\(preset.id)"
        showToast("Saved Filter: \(trimmed)")
    }

    private func syncRenderParams() {
        camera.renderParams = RenderParams(
            filterKey: settings.filterKey,
            filterStrength: settings.filterStrength,
            leicaStyle: settings.leicaStyle,
            authenticLighting: settings.authenticLighting,
            sceneTier: camera.sceneTier,
            exposureSec: camera.currentShutterSec,
            zoomRatio: Float(max(0.5, camera.currentZoom)),
            lensAperture: camera.currentAperture,
            palette: palette,
            adjust: adjust,
            aperture: aperture.active(inPhotoMode: isPhotoMode),
            body: settings.body,
            frameStyle: settings.frameStyle,
            autoFrame: settings.autoFrame,
            showLunaBadge: settings.showLunaLogo,
            lunaBadgeText: "IRO.\(activeMode.lunaBadgeSuffix)",
            customDeviceName: settings.customDeviceName,
            customSubtitle: settings.customSubtitle,
            masterLensName: settings.masterLensLabel
        )
    }

    private func accentForFilter(_ e: FilterEntry) -> Color {
        if e.isLunaAi { return XPanTheme.introRed }
        if e.cat == "Leica" { return XPanTheme.leicaRed }
        if e.cat == "Camera Looks" { return XPanTheme.amber }
        if e.cat == "XPan & Film" || e.cat == "Film" { return XPanTheme.orange }
        return Color(red: 0.45, green: 0.72, blue: 0.96)
    }

    private func filterSubtitle(_ e: FilterEntry) -> String {
        FilterLibrarySheet.subtitle(for: e)
    }

    private func showToast(_ text: String) {
        withAnimation { toastText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.1) {
            withAnimation { if toastText == text { toastText = nil } }
        }
    }
}

// MARK: - Full-Capsule Hit-Testable Pill Button Style

private struct SubModePillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1.0)
            .contentShape(Capsule())
    }
}

// MARK: - Interactive 2D Tone × Color Palette Pad (PaletteViews.kt)

struct PalettePad2D: View {
    @Binding var palette: PaletteSelection
    let accentColor: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let nx = CGFloat((palette.color + 100.0) / 200.0)
            let ny = CGFloat((100.0 - palette.tone) / 200.0)
            let kx = max(12, min(w - 12, nx * w))
            let ky = max(12, min(h - 12, ny * h))

            ZStack(alignment: .topTrailing) {
                ZStack {
                    // Background: Horizontal Muted -> Accent, overlaid with Vertical Bright -> Dark
                    RoundedRectangle(cornerRadius: 14)
                        .fill(
                            LinearGradient(colors: [Color(white: 0.42), accentColor], startPoint: .leading, endPoint: .trailing)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .fill(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.42), .clear, Color.black.opacity(0.68)],
                                        startPoint: .top, endPoint: .bottom
                                    )
                                )
                        )

                    // 9×5 Dot Grid with Gaussian Lens Magnification around Knob
                    Canvas { ctx, size in
                        let cols = 9
                        let rows = 5
                        for r in 0..<rows {
                            for c in 0..<cols {
                                let px = size.width * (CGFloat(c) + 0.5) / CGFloat(cols)
                                let py = size.height * (CGFloat(r) + 0.5) / CGFloat(rows)
                                let dist = hypot(px - kx, py - ky)
                                let boost = exp(-(dist * dist) / (2 * 26 * 26))
                                let rad: CGFloat = 1.6 + CGFloat(boost) * 2.2
                                ctx.fill(
                                    Path(ellipseIn: CGRect(x: px - rad, y: py - rad, width: rad * 2, height: rad * 2)),
                                    with: .color(.white.opacity(0.28 + 0.48 * boost))
                                )
                            }
                        }
                    }

                    // Subtle axis labels
                    VStack {
                        Text("BRIGHT")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(.white.opacity(0.65))
                            .padding(.top, 4)
                        Spacer()
                        HStack {
                            Text("MUTED")
                            Spacer()
                            Text("TONE \(Int(palette.tone)) · COLOR \(Int(palette.color))")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                            Spacer()
                            Text("VIVID")
                        }
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.75))
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                    }

                    // Draggable reticle knob
                    Circle()
                        .fill(Color.white)
                        .frame(width: 20, height: 20)
                        .overlay(Circle().stroke(XPanTheme.orange, lineWidth: 2.5))
                        .shadow(color: .black.opacity(0.5), radius: 5)
                        .position(x: kx, y: ky)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            var c = Double(max(0, min(1, val.location.x / max(1, w)))) * 200.0 - 100.0
                            var t = 100.0 - Double(max(0, min(1, val.location.y / max(1, h)))) * 200.0
                            // Magnetic center snap within ±4 (exact PaletteViews.kt)
                            if abs(c) < 4 { c = 0 }
                            if abs(t) < 4 { t = 0 }
                            if (c == 0 && palette.color != 0) || (t == 0 && palette.tone != 0) {
                                AudioHapticsEngine.shared.hapticSelection()
                            }
                            palette = PaletteSelection(tone: t, color: c)
                        }
                )

                // Auto-appearing Reset pill (hidden when neutral at 0/0)
                if !palette.isNeutral {
                    Button {
                        AudioHapticsEngine.shared.playFilterTick()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                            palette = PaletteSelection()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("Reset")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundColor(.white.opacity(0.92))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Color.black.opacity(0.50))
                        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .animation(.easeOut(duration: 0.16), value: palette.isNeutral)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.18), lineWidth: 1))
        }
    }
}

// MARK: - Mechanical Self-Timer Wind-Up Lever (TimerLeverView)

struct MechanicalTimerLeverButton: View {
    @Binding var windSeconds: Double
    let isRunning: Bool
    let onStart: () -> Void

    var body: some View {
        ZStack {
            Circle()
                .fill(Color(white: 0.14))
                .frame(width: 76, height: 76)
                .overlay(Circle().stroke(XPanTheme.orange, lineWidth: 2))

            // Wind-up lever arm
            Capsule()
                .fill(Color.white.opacity(0.9))
                .frame(width: 6, height: 30)
                .offset(y: -16)
                .rotationEffect(.degrees((windSeconds / 10.0) * 140.0 - 70.0))

            // Center trigger hub
            Button(action: onStart) {
                VStack(spacing: 1) {
                    Image(systemName: isRunning ? "stop.fill" : "timer")
                        .font(.system(size: 16, weight: .bold))
                    Text("\(Int(windSeconds))s")
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                }
                .foregroundColor(.white)
                .frame(width: 48, height: 48)
                .background(isRunning ? XPanTheme.introRed : XPanTheme.orange)
                .clipShape(Circle())
            }
        }
        .gesture(
            DragGesture()
                .onChanged { val in
                    let delta = -val.translation.height / 18.0
                    let next = max(1, min(10, (windSeconds + delta * 0.08).rounded()))
                    if next != windSeconds {
                        windSeconds = next
                        AudioHapticsEngine.shared.playFilterTick()
                    }
                }
        )
    }
}

// MARK: - Floating Right-Edge Vertical EV Slider (EvView)

struct VerticalEVSlider: View {
    @Binding var ev: Float
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let norm = CGFloat((3.0 - Double(ev)) / 6.0)
            let yPos = max(10, min(h - 10, norm * h))

            ZStack {
                VStack(spacing: 8) {
                    ForEach(0..<9, id: \.self) { i in
                        Rectangle()
                            .fill(Color.white.opacity(i == 4 ? 0.85 : 0.35))
                            .frame(width: i == 4 ? 14 : 7, height: 1.5)
                    }
                }
                .opacity(dragging || abs(ev) > 0.05 ? 0.95 : 0.35)

                VStack(spacing: 2) {
                    Image(systemName: "sun.max.fill")
                        .font(.system(size: 13))
                        .foregroundColor(XPanTheme.amber)
                    if dragging || abs(ev) > 0.05 {
                        Text(String(format: "%+.1f", ev))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .background(Color.black.opacity(0.65))
                            .clipShape(Capsule())
                    }
                }
                .position(x: geo.size.width * 0.5, y: yPos)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        dragging = true
                        let frac = max(0, min(1, val.location.y / max(1, h)))
                        let raw = Float(3.0 - Double(frac) * 6.0)
                        let snapped = abs(raw) < 0.12 ? 0.0 : (raw * 10).rounded() / 10
                        if snapped != ev {
                            ev = snapped
                            if snapped == 0 { AudioHapticsEngine.shared.hapticSelection() }
                        }
                    }
                    .onEnded { _ in
                        withAnimation { dragging = false }
                    }
            )
            .onTapGesture(count: 2) {
                ev = 0
                AudioHapticsEngine.shared.hapticSelection()
            }
        }
    }
}

// MARK: - Viewfinder Helpers (3x3 Grid, Spirit Level, Focus Box)

struct GridOverlay3x3: View {
    var body: some View {
        Canvas { ctx, size in
            let col = Color.white.opacity(0.22)
            for i in 1...2 {
                let x = size.width * CGFloat(i) / 3.0
                let y = size.height * CGFloat(i) / 3.0
                var p1 = Path(); p1.move(to: CGPoint(x: x, y: 0)); p1.addLine(to: CGPoint(x: x, y: size.height))
                var p2 = Path(); p2.move(to: CGPoint(x: 0, y: y)); p2.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(p1, with: .color(col), lineWidth: 0.6)
                ctx.stroke(p2, with: .color(col), lineWidth: 0.6)
            }
        }
        .allowsHitTesting(false)
    }
}

struct SpiritLevelOverlay: View {
    @ObservedObject var levelState: SpiritLevelState

    var body: some View {
        let isLevel = abs(levelState.rollDeg) < 1.5
        let clampedRoll = max(-15, min(15, levelState.rollDeg))
        return ZStack {
            HStack(spacing: 48) {
                Rectangle().fill(Color.white.opacity(0.35)).frame(width: 10, height: 1.2)
                Rectangle().fill(Color.white.opacity(0.35)).frame(width: 10, height: 1.2)
            }
            Rectangle()
                .fill(isLevel ? Color.white : XPanTheme.amber.opacity(0.85))
                .frame(width: 44, height: 1.8)
                .rotationEffect(.degrees(-clampedRoll))
                .offset(y: CGFloat(max(-14, min(14, levelState.pitchDeg * 0.6))))
        }
        .rotationEffect(.degrees(levelState.orientation.hudRotationDegrees))
        .animation(.easeOut(duration: 0.18), value: levelState.orientation)
        .allowsHitTesting(false)
    }
}

struct FocusReticleView: View {
    let locked: Bool
    let isAeAfLocked: Bool
    let dimmed: Bool

    var body: some View {
        VStack(spacing: 4) {
            if isAeAfLocked {
                Text("AE/AF LOCK")
                    .font(.system(size: 8.5, weight: .black))
                    .foregroundColor(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(XPanTheme.amber)
                    .clipShape(Capsule())
            }
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(
                        isAeAfLocked ? XPanTheme.amber : (locked ? Color(red: 0.486, green: 1.0, blue: 0.541) : Color.white),
                        lineWidth: isAeAfLocked ? 2.2 : 1.8
                    )
                // Center crosshair dot
                Circle()
                    .fill(isAeAfLocked ? XPanTheme.amber : (locked ? Color(red: 0.486, green: 1.0, blue: 0.541) : Color.white))
                    .frame(width: 4, height: 4)
            }
            .frame(width: locked ? 58 : 74, height: locked ? 58 : 74)
            .animation(.spring(response: 0.20, dampingFraction: 0.72), value: locked)
        }
        .opacity(dimmed ? 0.32 : 1.0)
        .allowsHitTesting(false)
    }
}

/// Native UIKit Tap + Long-Press recognizer on the viewfinder:
/// Instant single-tap response (zero long-press failure delay!) + clean 0.45s tap-and-hold AE/AF Lock.
struct ViewfinderTouchOverlay: UIViewRepresentable {
    let onTap: (CGPoint) -> Void
    let onLongPress: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap, onLongPress: onLongPress) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = true
        v.isMultipleTouchEnabled = true

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.numberOfTouchesRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator

        let lp = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        lp.minimumPressDuration = 0.45
        lp.allowableMovement = 14
        lp.cancelsTouchesInView = false
        lp.delegate = context.coordinator

        context.coordinator.tapRecognizer = tap
        context.coordinator.longPressRecognizer = lp

        v.addGestureRecognizer(tap)
        v.addGestureRecognizer(lp)
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onLongPress = onLongPress
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: (CGPoint) -> Void
        var onLongPress: (CGPoint) -> Void
        weak var tapRecognizer: UITapGestureRecognizer?
        weak var longPressRecognizer: UILongPressGestureRecognizer?
        private var suppressTapUntil: CFAbsoluteTime = 0

        init(onTap: @escaping (CGPoint) -> Void, onLongPress: @escaping (CGPoint) -> Void) {
            self.onTap = onTap
            self.onLongPress = onLongPress
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended else { return }
            // Never let a trailing tap undo a long-press AE/AF lock (C-T2)!
            guard CFAbsoluteTimeGetCurrent() >= suppressTapUntil else { return }
            if let lpState = longPressRecognizer?.state, lpState == .began || lpState == .changed {
                return
            }
            onTap(gr.location(in: gr.view))
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            switch gr.state {
            case .began:
                suppressTapUntil = CFAbsoluteTimeGetCurrent() + 0.55
                tapRecognizer?.isEnabled = false
                tapRecognizer?.isEnabled = true
                onLongPress(gr.location(in: gr.view))
            case .changed, .ended:
                suppressTapUntil = max(suppressTapUntil, CFAbsoluteTimeGetCurrent() + 0.30)
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // Allow pinch-to-zoom MagnificationGesture alongside tap/long-press, but never tap+longPress together
            if (gestureRecognizer === tapRecognizer && otherGestureRecognizer === longPressRecognizer) ||
               (gestureRecognizer === longPressRecognizer && otherGestureRecognizer === tapRecognizer) {
                return false
            }
            return true
        }
    }
}

// MARK: - iPhone-Style Curved Semicircle Arc Zoom Dial (Swipe Up -> Floating Semicircle + Slide Along Arc!) + Manual Macro Toggle

struct IPhoneZoomControlBar: View {
    let stops: [LensStop]
    let activeIndex: Int
    let currentZoom: CGFloat
    let minZoom: CGFloat
    let maxZoom: CGFloat
    let focalMM: Int
    let physicalLensTag: String
    let isFrontCamera: Bool
    let hasMacro: Bool
    let macroEnabled: Bool
    var compactLayout: Bool = false
    @Binding var expanded: Bool

    let onSelectStop: (Int) -> Void
    let onContinuousZoom: (CGFloat) -> Void
    let onInteractionActive: () -> Void
    let onInteractionEnded: () -> Void
    let onToggleMacro: () -> Void
    let onFlipCamera: () -> Void

    @State private var dragStartZoom: CGFloat? = nil
    @State private var dragAnchorX: CGFloat = 0
    @State private var lastTickBucket: Int = -1

    var body: some View {
        compactLensPills
            .opacity(expanded ? 0.01 : 1.0)
            .frame(maxWidth: compactLayout ? nil : .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            // highPriorityGesture with minimumDistance: 10 + global space lets normal taps hit child Buttons
            // while ANY swipe up or horizontal drag starting on a lens button immediately opens & scrubs the semicircle arc!
            .highPriorityGesture(
                DragGesture(minimumDistance: 10, coordinateSpace: .global)
                    .onChanged { val in
                        onInteractionActive()
                        if dragStartZoom == nil {
                            dragStartZoom = currentZoom
                            dragAnchorX = val.startLocation.x
                        }

                        // Swipe UP (dy < -12) OR slide left/right (|dx| > 10) -> open the floating curved semicircle wheel!
                        if !expanded {
                            if val.translation.height < -12 {
                                dragAnchorX = val.location.x
                                dragStartZoom = currentZoom
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                    expanded = true
                                }
                                AudioHapticsEngine.shared.hapticMedium()
                                return
                            } else if abs(val.translation.width) > 10 {
                                dragAnchorX = val.startLocation.x
                                dragStartZoom = currentZoom
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                    expanded = true
                                }
                                AudioHapticsEngine.shared.hapticLight()
                            } else {
                                return
                            }
                        }

                        // Continuous scrubbing right after swiping up without lifting finger!
                        let base = dragStartZoom ?? currentZoom
                        let dx = val.location.x - dragAnchorX
                        let logDelta = -dx / 122.0
                        let rawZoom = base * pow(2.0, logDelta)
                        let clamped = max(minZoom, min(maxZoom, rawZoom))

                        var finalZoom = clamped
                        for st in stops {
                            if abs(clamped - st.displayZoom) / max(0.5, st.displayZoom) < 0.028 {
                                finalZoom = st.displayZoom
                                break
                            }
                        }

                        let bucket = Int((log2(max(0.25, finalZoom)) * 12.0).rounded())
                        if bucket != lastTickBucket {
                            lastTickBucket = bucket
                            AudioHapticsEngine.shared.hapticSelection()
                        }
                        onContinuousZoom(finalZoom)
                    }
                    .onEnded { _ in
                        dragStartZoom = nil
                        if expanded {
                            onInteractionEnded()
                        }
                    }
            )
    }

    private var compactLensPills: some View {
        VStack(spacing: 2) {
            // Subtle pull-up indicator chevron (also tappable to pop open the semicircle dial!)
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    expanded = true
                }
                AudioHapticsEngine.shared.hapticLight()
                onInteractionEnded()
            } label: {
                Image(systemName: "chevron.compact.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white.opacity(0.45))
                    .frame(width: 50, height: 10)
            }
            .buttonStyle(.plain)

            let btnSize: CGFloat = compactLayout ? 32 : 34
            let activeBtnWidth: CGFloat = compactLayout ? 38 : 42
            let pillSpacing: CGFloat = compactLayout ? 5.5 : 8
            let pillHPad: CGFloat = compactLayout ? 8 : 10
            HStack(spacing: pillSpacing) {
                // Manual Macro Toggle Button (no unwanted auto-macro!)
                if hasMacro && !isFrontCamera {
                    Button(action: onToggleMacro) {
                        Image(systemName: "camera.macro")
                            .font(.system(size: compactLayout ? 12.5 : 13.5, weight: .bold))
                            .foregroundColor(macroEnabled ? .black : .white.opacity(0.85))
                            .frame(width: btnSize, height: btnSize)
                            .background(macroEnabled ? XPanTheme.amber : Color(white: 0.14).opacity(0.92))
                            .clipShape(Circle())
                            .overlay(Circle().stroke(macroEnabled ? XPanTheme.amber : Color.white.opacity(0.16), lineWidth: 1.2))
                    }
                }

                // Optical Lens Stops (.5, 1x, 2, 5/3)
                ForEach(Array(stops.enumerated()), id: \.element.id) { idx, stop in
                    let active = (idx == activeIndex && !isFrontCamera && !macroEnabled)
                    let stopFont: CGFloat = active ? (compactLayout ? 11.5 : 12.0) : (compactLayout ? 10.5 : 11.0)
                    Button {
                        onSelectStop(idx)
                    } label: {
                        Text(active ? "\(stop.label)×" : stop.label)
                            .font(.system(size: stopFont, weight: .bold))
                            .foregroundColor(active ? XPanTheme.amber : .white.opacity(0.86))
                            .frame(width: active ? activeBtnWidth : btnSize, height: btnSize)
                            .background(Color(white: 0.14).opacity(0.92))
                            .clipShape(Circle())
                            .overlay(Circle().stroke(active ? XPanTheme.orange : Color.white.opacity(0.16), lineWidth: active ? 1.6 : 1))
                    }
                }

                // Flip Front/Back Camera
                Button(action: onFlipCamera) {
                    Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                        .font(.system(size: compactLayout ? 12 : 13, weight: .semibold))
                        .foregroundColor(isFrontCamera ? XPanTheme.orange : .white.opacity(0.85))
                        .frame(width: btnSize, height: btnSize)
                        .background(Color(white: 0.14).opacity(0.92))
                        .clipShape(Circle())
                        .overlay(Circle().stroke(isFrontCamera ? XPanTheme.orange : Color.white.opacity(0.16), lineWidth: 1))
                }
            }
            .padding(.horizontal, pillHPad)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.55))
            .clipShape(Capsule())
        }
    }
}

// MARK: - Standalone Floating Curved Semicircle Arc Zoom Wheel (Full 132pt Hit Area!)

struct SemicircleArcZoomWheel: View {
    let stops: [LensStop]
    let currentZoom: CGFloat
    let minZoom: CGFloat
    let maxZoom: CGFloat
    let focalMM: Int
    let physicalLensTag: String

    let onContinuousZoom: (CGFloat) -> Void
    let onInteractionActive: () -> Void
    let onInteractionEnded: () -> Void
    let onDismiss: () -> Void

    @State private var dragStartZoom: CGFloat? = nil
    @State private var lastTickBucket: Int = -1

    var body: some View {
        VStack(spacing: 4) {
            // Live Apex Readout Pill ("5.0× · 120mm · TELE") + Close button
            HStack(spacing: 6) {
                Text(String(format: "%.1f×", currentZoom))
                    .font(.system(size: 14.5, weight: .black, design: .monospaced))
                    .foregroundColor(XPanTheme.amber)
                Text("· \(focalMM)mm")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.90))
                Text(physicalLensTag)
                    .font(.system(size: 9.5, weight: .black))
                    .foregroundColor(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(physicalLensTag == "TELE" || physicalLensTag == "MACRO" ? XPanTheme.amber : XPanTheme.orange)
                    .clipShape(Capsule())
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(.white.opacity(0.60))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.84))
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
            .clipShape(Capsule())

            // Curved Semicircular Arc Dial Canvas (Full width × 96pt touch target!)
            GeometryReader { g in
                let w = g.size.width
                let h = g.size.height
                let radius: CGFloat = max(195, w * 0.54)
                let center = CGPoint(x: w / 2, y: radius + 14)
                let logMin = log2(max(0.25, minZoom))
                let logMax = log2(max(minZoom + 0.5, maxZoom))
                let logCur = log2(max(minZoom, min(maxZoom, currentZoom)))
                let radPerOctave: Double = 0.44

                ZStack {
                    Canvas { ctx, size in
                        let discPath = Path { p in
                            p.addArc(center: center, radius: radius + 12, startAngle: .degrees(-142), endAngle: .degrees(-38), clockwise: false)
                            p.addArc(center: center, radius: radius - 66, startAngle: .degrees(-38), endAngle: .degrees(-142), clockwise: true)
                            p.closeSubpath()
                        }
                        ctx.fill(discPath, with: .color(Color.black.opacity(0.80)))
                        ctx.stroke(discPath, with: .color(.white.opacity(0.22)), lineWidth: 1.1)

                        let step = 1.0 / 12.0
                        var v = logMin
                        var idx = 0
                        while v <= logMax + 0.001 {
                            let angle = -.pi / 2.0 + (v - logCur) * radPerOctave
                            if angle >= -.pi / 2.0 - 0.84 && angle <= -.pi / 2.0 + 0.84 {
                                let edgeFade = max(0.08, 1.0 - abs(angle + .pi / 2.0) / 0.86)
                                let isMajor = (idx % 6 == 0)
                                let outerR = radius + 7
                                let innerR = radius - (isMajor ? 16 : 7)
                                let p1 = CGPoint(x: center.x + cos(angle) * outerR, y: center.y + sin(angle) * outerR)
                                let p2 = CGPoint(x: center.x + cos(angle) * innerR, y: center.y + sin(angle) * innerR)
                                var tick = Path(); tick.move(to: p1); tick.addLine(to: p2)
                                ctx.stroke(
                                    tick,
                                    with: .color(.white.opacity(edgeFade * (isMajor ? 0.95 : 0.48))),
                                    lineWidth: isMajor ? 2.1 : 1.1
                                )
                            }
                            v += step
                            idx += 1
                        }

                        // Glowing Orange Apex Needle at top-center
                        let n1 = CGPoint(x: center.x, y: center.y - (radius + 12))
                        let n2 = CGPoint(x: center.x, y: center.y - (radius - 20))
                        var needle = Path(); needle.move(to: n1); needle.addLine(to: n2)
                        ctx.stroke(needle, with: .color(XPanTheme.orange), lineWidth: 3.0)
                    }

                    // Curved Focal Stop Labels along inner arc (.5×, 1×, 2×, 3×/5×, 10×, 15×)
                    ForEach(arcMarkers, id: \.zoom) { marker in
                        let lv = log2(max(0.25, marker.zoom))
                        let angle = -.pi / 2.0 + (lv - logCur) * radPerOctave
                        if angle >= -.pi / 2.0 - 0.72 && angle <= -.pi / 2.0 + 0.72 {
                            let labelR = radius - 35
                            let x = center.x + CGFloat(cos(angle)) * labelR
                            let y = center.y + CGFloat(sin(angle)) * labelR
                            let isNear = abs(marker.zoom - currentZoom) / max(0.5, marker.zoom) < 0.08
                            Text(marker.text)
                                .font(.system(size: isNear ? 12.5 : 10.5, weight: isNear ? .black : .bold, design: .monospaced))
                                .foregroundColor(isNear ? XPanTheme.amber : .white.opacity(0.76))
                                .rotationEffect(.radians(angle + .pi / 2.0))
                                .position(x: x, y: y)
                        }
                    }
                }
                .frame(width: w, height: h)
                .clipped()
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { val in
                            onInteractionActive()
                            if dragStartZoom == nil { dragStartZoom = currentZoom }
                            // Swipe down dismisses wheel
                            if val.translation.height > 48 && abs(val.translation.width) < 34 {
                                dragStartZoom = nil
                                AudioHapticsEngine.shared.hapticLight()
                                onDismiss()
                                return
                            }
                            let base = dragStartZoom ?? currentZoom
                            let logDelta = -val.translation.width / 122.0
                            let rawZoom = base * pow(2.0, logDelta)
                            let clamped = max(minZoom, min(maxZoom, rawZoom))

                            var finalZoom = clamped
                            for st in stops {
                                if abs(clamped - st.displayZoom) / max(0.5, st.displayZoom) < 0.028 {
                                    finalZoom = st.displayZoom
                                    break
                                }
                            }
                            let bucket = Int((log2(max(0.25, finalZoom)) * 12.0).rounded())
                            if bucket != lastTickBucket {
                                lastTickBucket = bucket
                                AudioHapticsEngine.shared.hapticSelection()
                            }
                            onContinuousZoom(finalZoom)
                        }
                        .onEnded { _ in
                            dragStartZoom = nil
                            onInteractionEnded()
                        }
                )
            }
            .frame(height: 96)
        }
        .frame(height: 132)
    }

    private var arcMarkers: [(zoom: CGFloat, text: String)] {
        var list: [(CGFloat, String)] = stops.map { ($0.displayZoom, "\($0.label)×") }
        let extra: [CGFloat] = [3.0, 5.0, 10.0, 15.0]
        for z in extra where z >= minZoom && z <= maxZoom {
            if !list.contains(where: { abs($0.0 - z) < 0.2 }) {
                list.append((z, "\(Int(z))×"))
            }
        }
        return list.sorted { $0.0 < $1.0 }
    }
}

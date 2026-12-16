import SwiftUI

// MARK: - Full Vertical Launch Intro & Interactive Onboarding Cutscene

struct VerticalLaunchIntroView: View {
    let onFinish: (CaptureBody) -> Void

    private enum Stage {
        case holdStart
        case logoSuck
        case freeDrag
        case waveGreeting
        case featureTour
        case modePicker
    }

    @State private var stage: Stage = .holdStart
    @State private var fadeToCamera = false

    // Stage 0: Hold-to-Start
    @State private var isHolding = false
    @State private var holdProgress: CGFloat = 0
    @State private var holdTimer: Timer?
    @State private var auraPhase: CGFloat = 0

    // Stage 1: Logo Bloom & Letter Suck
    @State private var logoTime: Double = 0
    @State private var logoTimer: Timer?
    @State private var suckSoundPlayed = false

    // Stage 2: Free-Drag Red Dot
    @State private var dotPos: CGPoint = .zero
    @State private var dotInitialized = false
    @State private var isDraggingDot = false
    @State private var inTriggerZone = false
    @State private var idlePulse: CGFloat = 0

    // Stage 3: Launch, Drop, Misty Wave, Floating Gallery & Greeting
    @State private var waveTime: Double = 0
    @State private var waveTimer: Timer?
    @State private var dropOrigin: CGPoint = .zero
    @State private var dropSoundPlayed = false
    @State private var greetingSoundPlayed = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                switch stage {
                case .holdStart:
                    holdStartStage(w: w, h: h)
                case .logoSuck:
                    logoSuckStage(w: w, h: h)
                case .freeDrag:
                    freeDragStage(w: w, h: h)
                case .waveGreeting:
                    waveGreetingStage(w: w, h: h)
                case .featureTour:
                    VerticalFeatureTourView {
                        withAnimation(.easeInOut(duration: 0.35)) {
                            stage = .modePicker
                        }
                    }
                    .transition(.opacity)
                case .modePicker:
                    verticalModePickerStage(w: w, h: h)
                        .transition(.opacity)
                }

                // Clean top-right Skip button on intro stages
                if stage != .modePicker {
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                cleanupTimers()
                                finishWithBody(AppSettings.shared.body)
                            } label: {
                                Text("Skip")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white.opacity(0.55))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(Color.white.opacity(0.08))
                                    .clipShape(Capsule())
                            }
                            .padding(.top, max(geo.safeAreaInsets.top, 14) + 6)
                            .padding(.trailing, 18)
                        }
                        Spacer()
                    }
                }

                if fadeToCamera {
                    Color.black
                        .ignoresSafeArea()
                        .transition(.opacity)
                }
            }
            .onAppear {
                withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                    auraPhase = 1.0
                }
            }
            .onDisappear {
                cleanupTimers()
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Stage 0: Hold-to-Start Red Shutter Orb

    private func holdStartStage(w: CGFloat, h: CGFloat) -> some View {
        let btnDiam = min(w, h) * 0.31
        return VStack(spacing: 34) {
            Spacer()
            ZStack {
                // Pulsing red radial aura
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [XPanTheme.introRed.opacity(0.42 + 0.18 * auraPhase), .clear],
                            center: .center,
                            startRadius: btnDiam * 0.35,
                            endRadius: btnDiam * (0.95 + 0.14 * auraPhase)
                        )
                    )
                    .frame(width: btnDiam * 2.2, height: btnDiam * 2.2)

                // Outer white track ring
                Circle()
                    .stroke(Color.white.opacity(0.22), lineWidth: 3)
                    .frame(width: btnDiam + 18, height: btnDiam + 18)

                // Red progress ring (fills over 650ms)
                Circle()
                    .trim(from: 0, to: holdProgress)
                    .stroke(XPanTheme.introRed, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: btnDiam + 18, height: btnDiam + 18)

                // 3D glossy red shutter button
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color(red: 1.0, green: 0.39, blue: 0.33), XPanTheme.introRed, Color(red: 0.64, green: 0.07, blue: 0.07)],
                            center: UnitPoint(x: 0.36, y: 0.30),
                            startRadius: 4,
                            endRadius: btnDiam * 0.65
                        )
                    )
                    .frame(width: btnDiam, height: btnDiam)
                    .shadow(color: XPanTheme.introRed.opacity(0.55), radius: 22, y: 6)
                    .scaleEffect(isHolding ? 0.91 : 1.0)
                    .animation(.easeOut(duration: 0.11), value: isHolding)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !isHolding { beginHold() }
                            }
                            .onEnded { _ in
                                cancelHold()
                            }
                    )
            }

            VStack(spacing: 6) {
                Text("HOLD TO BEGIN")
                    .font(.system(size: 13, weight: .bold))
                    .tracking(2.8)
                    .foregroundColor(.white.opacity(0.86))
                Text("XPAN LEICA · LUNA.4I")
                    .font(.system(size: 11, weight: .medium))
                    .tracking(2.2)
                    .foregroundColor(.white.opacity(0.42))
            }
            Spacer()
        }
    }

    private func beginHold() {
        isHolding = true
        AudioHapticsEngine.shared.playHoldPress()
        holdTimer?.invalidate()
        let start = CFAbsoluteTimeGetCurrent()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { timer in
            let p = min(1.0, (CFAbsoluteTimeGetCurrent() - start) / 0.65)
            holdProgress = CGFloat(p)
            if p >= 1.0 {
                timer.invalidate()
                holdTimer = nil
                AudioHapticsEngine.shared.playHoldComplete()
                startLogoSuckStage()
            }
        }
    }

    private func cancelHold() {
        isHolding = false
        holdTimer?.invalidate()
        holdTimer = nil
        withAnimation(.easeOut(duration: 0.25)) {
            holdProgress = 0
        }
    }

    // MARK: - Stage 1: "XPan Leica." Logo Bloom & Magnetic Letter Suck (0.00s - 1.95s)

    private func startLogoSuckStage() {
        logoTime = 0
        suckSoundPlayed = false
        stage = .logoSuck
        AudioHapticsEngine.shared.playLogoBloom()
        let start = CFAbsoluteTimeGetCurrent()
        logoTimer?.invalidate()
        logoTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { timer in
            let t = CFAbsoluteTimeGetCurrent() - start
            logoTime = t
            if t >= 1.22 && !suckSoundPlayed {
                suckSoundPlayed = true
                AudioHapticsEngine.shared.playIntroLetterSuck()
            }
            if t >= 2.02 {
                timer.invalidate()
                logoTimer = nil
                dotInitialized = false
                stage = .freeDrag
            }
        }
    }

    private func logoSuckStage(w: CGFloat, h: CGFloat) -> some View {
        let letters = Array("XPan Leica")
        let t = logoTime
        let bloomAlpha = smoothstep(0.05, 0.78, t)
        let bloomScale = 0.94 + 0.06 * bloomAlpha
        let colorMorph = smoothstep(0.85, 1.24, t)
        let dotPulse = t >= 1.22 ? (1.0 + 0.38 * sin(min(1.0, (t - 1.22) / 0.75) * .pi)) : 1.0
        let fontSize = min(w * 0.112, 44.0)
        let dotSize = fontSize * 0.24

        return ZStack {
            // Subtle red dot glow building during suck
            Circle()
                .fill(
                    RadialGradient(
                        colors: [XPanTheme.introRed.opacity(0.45 * smoothstep(1.20, 1.85, t)), .clear],
                        center: .center,
                        startRadius: 2,
                        endRadius: 90
                    )
                )
                .frame(width: 180, height: 180)
                .offset(x: fontSize * 2.55)

            HStack(spacing: 1) {
                ForEach(Array(letters.enumerated()), id: \.offset) { idx, ch in
                    let revIdx = letters.count - 1 - idx
                    let suckStart = 1.22 + Double(revIdx) * 0.045
                    let sp = max(0, min(1, (t - suckStart) / 0.40))
                    let pull = sp * sp
                    let charColor = Color(
                        red: 1.0 - (1.0 - 0.91) * colorMorph,
                        green: 1.0 - (1.0 - 0.157) * colorMorph,
                        blue: 1.0 - (1.0 - 0.157) * colorMorph
                    )
                    Text(String(ch))
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundColor(charColor)
                        .scaleEffect(max(0.06, 1.0 - 0.92 * pull))
                        .opacity(bloomAlpha * (1.0 - pull))
                        .offset(x: pull * CGFloat(revIdx + 1) * (fontSize * 0.56))
                }

                // Signature red dot
                Circle()
                    .fill(XPanTheme.introRed)
                    .frame(width: dotSize, height: dotSize)
                    .scaleEffect(dotPulse)
                    .opacity(bloomAlpha)
                    .offset(y: fontSize * 0.24)
            }
            .scaleEffect(bloomScale)
        }
    }

    // MARK: - Stage 2: Interactive Free-Drag Red Dot (Portrait Bottom Trigger Zone)

    private func freeDragStage(w: CGFloat, h: CGFloat) -> some View {
        let center = CGPoint(x: w / 2, y: h * 0.48)
        let dotR = min(w, h) * 0.056
        let pos = dotInitialized ? dotPos : center
        let proximity = max(0, min(1, (pos.y - h * 0.56) / (h * 0.24)))

        return ZStack {
            // Bottom-center warm amber-gold-to-red trigger bloom
            if proximity > 0.01 {
                Ellipse()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 1.0, green: 0.886, blue: 0.494).opacity(0.65 * proximity),
                                Color(red: 1.0, green: 0.420, blue: 0.157).opacity(0.45 * proximity),
                                XPanTheme.introRed.opacity(0.25 * proximity),
                                .clear
                            ],
                            center: .center,
                            startRadius: 6,
                            endRadius: w * 0.55
                        )
                    )
                    .frame(width: w * 1.1, height: h * 0.34)
                    .position(x: w / 2, y: h * 0.96)

                // Luminous bottom edge bar
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.clear, Color(red: 1.0, green: 0.88, blue: 0.50), .white, Color(red: 1.0, green: 0.88, blue: 0.50), .clear],
                            startPoint: .leading, endPoint: .trailing
                        )
                    )
                    .frame(width: w * (0.35 + 0.35 * proximity), height: 5)
                    .position(x: w / 2, y: h - 10)
                    .opacity(Double(proximity))
            }

            // Idle concentric coral rings + 4 directional chevrons around center dot
            if !isDraggingDot {
                ZStack {
                    ForEach(0..<2, id: \.self) { ring in
                        Circle()
                            .stroke(Color(red: 1.0, green: 0.42, blue: 0.34).opacity(0.45 * (1.0 - idlePulse)), lineWidth: 1.5)
                            .frame(width: dotR * 2.2 + CGFloat(ring) * 26 + idlePulse * 54,
                                   height: dotR * 2.2 + CGFloat(ring) * 26 + idlePulse * 54)
                    }
                    // Downward chevron cue
                    VStack(spacing: 4) {
                        Image(systemName: "chevron.down")
                        Image(systemName: "chevron.down")
                            .opacity(0.55)
                    }
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white.opacity(0.55))
                    .offset(y: dotR + 36 + idlePulse * 8)

                    Text("DRAG DOWN TO IGNITE")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(2.4)
                        .foregroundColor(.white.opacity(0.48))
                        .offset(y: dotR + 82)
                }
                .position(center)
            }

            // Interactive glowing red orb
            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color(red: 1.0, green: 0.45, blue: 0.36), XPanTheme.introRed],
                        center: UnitPoint(x: 0.35, y: 0.35),
                        startRadius: 2,
                        endRadius: dotR * 1.15
                    )
                )
                .frame(width: dotR * 2, height: dotR * 2)
                .shadow(color: XPanTheme.introRed.opacity(0.75), radius: inTriggerZone ? 28 : 16)
                .scaleEffect(inTriggerZone ? 1.18 : (isDraggingDot ? 1.08 : 1.0))
                .position(pos)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            isDraggingDot = true
                            dotInitialized = true
                            dotPos = val.location
                            let nowIn = abs(val.location.x - w / 2) <= w * 0.30 && val.location.y >= h * 0.72
                            if nowIn && !inTriggerZone {
                                AudioHapticsEngine.shared.hapticMedium()
                            }
                            inTriggerZone = nowIn
                        }
                        .onEnded { val in
                            isDraggingDot = false
                            let triggered = abs(val.location.x - w / 2) <= w * 0.30 && val.location.y >= h * 0.72
                            if triggered {
                                startWaveGreetingStage(from: val.location)
                            } else {
                                inTriggerZone = false
                                withAnimation(.spring(response: 0.38, dampingFraction: 0.68)) {
                                    dotPos = center
                                }
                            }
                        }
                )
        }
        .onAppear {
            dotPos = center
            dotInitialized = true
            idlePulse = 0
            withAnimation(.easeOut(duration: 1.35).repeatForever(autoreverses: false)) {
                idlePulse = 1.0
            }
        }
    }

    // MARK: - Stage 3: Drop Impact, Misty Warm Wave, Portrait Floating Gallery & Greeting

    private func startWaveGreetingStage(from origin: CGPoint) {
        dropOrigin = origin
        waveTime = 0
        dropSoundPlayed = false
        greetingSoundPlayed = false
        stage = .waveGreeting
        let start = CFAbsoluteTimeGetCurrent()
        waveTimer?.invalidate()
        waveTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in
            let t = CFAbsoluteTimeGetCurrent() - start
            waveTime = t
            if t >= 0.70 && !dropSoundPlayed {
                dropSoundPlayed = true
                AudioHapticsEngine.shared.playIntroDotDrop()
            }
            if t >= 1.65 && !greetingSoundPlayed {
                greetingSoundPlayed = true
                AudioHapticsEngine.shared.playGreetingReveal()
            }
        }
    }

    private func waveGreetingStage(w: CGFloat, h: CGFloat) -> some View {
        let lt = waveTime
        let dotR = min(w, h) * 0.056

        // Launch (0..0.34) -> Apex Hang (0.34..0.46) -> Gravity Drop (0.46..0.72)
        let dotY: CGFloat
        let dotX: CGFloat
        let dotAlpha: Double
        if lt < 0.34 {
            let u = lt / 0.34
            let ease = 1.0 - pow(1.0 - u, 3.0)
            dotX = dropOrigin.x + (w / 2 - dropOrigin.x) * CGFloat(ease)
            dotY = dropOrigin.y + (h * 0.18 - dropOrigin.y) * CGFloat(ease)
            dotAlpha = 1.0
        } else if lt < 0.46 {
            let u = (lt - 0.34) / 0.12
            dotX = w / 2
            dotY = h * 0.18 - CGFloat(sin(u * .pi) * 8.0)
            dotAlpha = 1.0
        } else if lt < 0.74 {
            let u = (lt - 0.46) / 0.28
            dotX = w / 2
            dotY = h * 0.18 + (h * 0.88) * CGFloat(u * u * u)
            dotAlpha = u > 0.82 ? max(0, 1.0 - (u - 0.82) / 0.18) : 1.0
        } else {
            dotX = w / 2; dotY = h + 40; dotAlpha = 0
        }

        // Misty Warm Wave (0.72 .. 2.70)
        let waveU = max(0, min(1, (lt - 0.72) / 1.90))
        let waveFade = lt >= 0.72 ? (sin(waveU * .pi) * (1.0 - 0.35 * waveU)) : 0
        let diag = sqrt(w * w + h * h)

        // Floating Gallery (lt >= 1.18)
        let galleryAlpha = smoothstep(1.18, 1.95, lt)
        let greetingAlpha = smoothstep(1.65, 2.20, lt)
        let dotFinalAlpha = smoothstep(2.05, 2.55, lt)
        let btnAlpha = smoothstep(2.45, 2.95, lt)

        return ZStack {
            // 1. 8 Portrait-Safe Floating Sample Photos (2 top lanes, 2 bottom lanes)
            if galleryAlpha > 0.01 {
                portraitFloatingGallery(w: w, h: h, time: lt)
                    .opacity(galleryAlpha * 0.88)
            }

            // 2. Vertical Elliptical Center Mask keeping greeting crisp
            RadialGradient(
                colors: [Color.black.opacity(0.95), Color.black.opacity(0.80), .clear],
                center: .center,
                startRadius: w * 0.16,
                endRadius: h * 0.42
            )
            .scaleEffect(x: 0.96, y: 1.14)
            .opacity(galleryAlpha)

            // 3. Misty Warm Wave (3 layered radial gradients expanding from bottom center)
            if waveFade > 0.005 {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 1.0, green: 0.886, blue: 0.494).opacity(0.70 * waveFade),
                                Color(red: 1.0, green: 0.482, blue: 0.161).opacity(0.50 * waveFade),
                                XPanTheme.introRed.opacity(0.28 * waveFade),
                                .clear
                            ],
                            center: .center,
                            startRadius: 8,
                            endRadius: diag * CGFloat(0.22 + 0.95 * waveU)
                        )
                    )
                    .frame(width: diag * 2.1, height: diag * 2.1)
                    .position(x: w / 2, y: h * (1.0 - 0.25 * CGFloat(waveU)))
            }

            // 4. Falling / Launching Red Dot
            if dotAlpha > 0.01 {
                Circle()
                    .fill(XPanTheme.introRed)
                    .frame(width: dotR * 2, height: dotR * 2)
                    .shadow(color: XPanTheme.introRed.opacity(0.8), radius: 18)
                    .position(x: dotX, y: dotY)
                    .opacity(dotAlpha)
            }

            // 5. Center Greeting & Vertical Continue Pill
            VStack(spacing: 24) {
                HStack(spacing: 0) {
                    Text("Hello, photographer")
                        .font(.system(size: min(w * 0.074, 30), weight: .bold))
                        .foregroundColor(.white)
                    Text(".")
                        .font(.system(size: min(w * 0.082, 34), weight: .black))
                        .foregroundColor(XPanTheme.introRed)
                        .opacity(dotFinalAlpha)
                }
                .opacity(greetingAlpha)
                .offset(y: (1.0 - greetingAlpha) * 24)

                Text("65:24 Cinema Panorama · 250+ Looks · LUNA.4I")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.62))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .opacity(greetingAlpha)

                Button {
                    waveTimer?.invalidate()
                    waveTimer = nil
                    AudioHapticsEngine.shared.playSlideWhoosh(0)
                    withAnimation(.easeInOut(duration: 0.35)) {
                        stage = .featureTour
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text("Explore")
                            .font(.system(size: 16, weight: .bold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 34)
                    .padding(.vertical, 14)
                    .background(XPanTheme.introRed)
                    .clipShape(Capsule())
                    .shadow(color: XPanTheme.introRed.opacity(0.45), radius: 14, y: 4)
                }
                .opacity(btnAlpha)
                .scaleEffect(0.92 + 0.08 * btnAlpha)
            }
        }
    }

    private func portraitFloatingGallery(w: CGFloat, h: CGFloat, time: Double) -> some View {
        // 8 sample photos arranged in 2 top portrait lanes (11%, 23% H) & 2 bottom portrait lanes (77%, 89% H)
        let cardW = w * 0.30
        let cardH = cardW * 0.88
        let lanes: [(yFrac: CGFloat, dir: CGFloat, speed: Double, tilt: Double)] = [
            (0.11,  1, 22, -7),
            (0.23, -1, 18,  6),
            (0.77,  1, 20,  8),
            (0.89, -1, 24, -6),
        ]

        return ZStack {
            ForEach(0..<8, id: \.self) { idx in
                let lane = lanes[idx % 4]
                let slotInLane = idx / 4
                let span = w + cardW * 1.6
                let rawX = (CGFloat(slotInLane) * span * 0.52 + CGFloat(time * lane.speed) * lane.dir)
                    .truncatingRemainder(dividingBy: span)
                let wrappedX = rawX < 0 ? rawX + span : rawX
                let xPos = wrappedX - cardW * 0.8
                let bob = CGFloat(sin(time * 1.4 + Double(idx) * 1.3) * 6.0)
                let yPos = h * lane.yFrac + bob

                if let ui = BundledMedia.image("intro_p\(idx + 1).jpg") {
                    Image(uiImage: ui)
                        .resizable()
                        .scaledToFill()
                        .frame(width: cardW, height: cardH)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.white.opacity(0.16), lineWidth: 1)
                        )
                        .rotationEffect(.degrees(lane.tilt))
                        .position(x: xPos, y: yPos)
                }
            }
        }
    }

    // MARK: - Stage 5: Vertical Mode Picker (Stacked XPan 65:24 & Photo 4:3)

    private func verticalModePickerStage(w: CGFloat, h: CGFloat) -> some View {
        VStack(spacing: 20) {
            Spacer()
            VStack(spacing: 8) {
                Text("CHOOSE YOUR FORMAT")
                    .font(.system(size: 12, weight: .bold))
                    .tracking(2.8)
                    .foregroundColor(XPanTheme.orange)
                Text("Select Starting Body")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(.white)
                Text("You can switch instantly anytime from the top pill.")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.56))
            }
            .padding(.bottom, 8)

            // Vertically stacked mode cards (portrait-first!)
            modeCard(
                title: "XPan 65:24",
                subtitle: "Cinematic ultra-wide film panorama",
                imageName: "cam_xpan.png",
                accent: XPanTheme.orange
            ) {
                AudioHapticsEngine.shared.playModeSelect()
                finishWithBody(.xpan)
            }

            modeCard(
                title: "Photo 4:3",
                subtitle: "Medium-format vertical GCam viewfinder",
                imageName: "cam_x2d.png",
                accent: XPanTheme.leicaRed
            ) {
                AudioHapticsEngine.shared.playModeSelect()
                finishWithBody(.photo43)
            }

            Spacer()
        }
        .padding(.horizontal, 24)
    }

    private func modeCard(title: String, subtitle: String, imageName: String, accent: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                if let img = BundledMedia.image(imageName) {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 112, height: 78)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(.white)
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundColor(.white.opacity(0.62))
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right.circle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(accent)
            }
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 22)
                    .fill(Color(white: 0.11))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22)
                            .stroke(accent.opacity(0.45), lineWidth: 1.2)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func finishWithBody(_ chosen: CaptureBody) {
        cleanupTimers()
        AudioHapticsEngine.shared.playClosingChord()
        withAnimation(.easeIn(duration: 0.28)) {
            fadeToCamera = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
            onFinish(chosen)
        }
    }

    private func cleanupTimers() {
        holdTimer?.invalidate(); holdTimer = nil
        logoTimer?.invalidate(); logoTimer = nil
        waveTimer?.invalidate(); waveTimer = nil
    }

    private func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = max(0, min(1, (x - e0) / (e1 - e0)))
        return t * t * (3.0 - 2.0 * t)
    }
}

// MARK: - Vertical 5-Slide Interactive Feature Tour (Portrait-Native)

struct VerticalFeatureTourView: View {
    let onComplete: () -> Void

    @State private var slide = 0
    @State private var aiCardIdx = 0
    @State private var swipeOffset: CGFloat = 0
    @State private var hintBounce: CGFloat = 0

    private let aiItems: [(name: String, img: String, desc: String)] = [
        ("LUNA Cinema", "tour_ai_cinema.jpg", "Deep filmic contrast, sculpted shadows, and optical vignette."),
        ("LUNA Real Color", "tour_ai_real.jpg", "Faithful color reproduction with intelligent white-balance neutrality."),
        ("LUNA Vibrant", "tour_ai_vibrant.jpg", "Adaptive scene saturation with natural skin-tone protection.")
    ]

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    // Top progress indicators
                    HStack(spacing: 6) {
                        ForEach(0..<5, id: \.self) { i in
                            Capsule()
                                .fill(i <= slide ? XPanTheme.introRed : Color.white.opacity(0.20))
                                .frame(height: 3.5)
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, max(geo.safeAreaInsets.top, 20) + 46)

                    Spacer(minLength: 14)

                    Group {
                        switch slide {
                        case 0: slide0XPan(w: w)
                        case 1: slide1MediumFormat(w: w)
                        case 2: slide2CaptureModes()
                        case 3: slide3LunaAiDeck(w: w)
                        default: slide4Closing()
                        }
                    }
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 20)),
                        removal: .opacity.combined(with: .offset(y: -20))
                    ))

                    Spacer(minLength: 16)

                    // Bottom tap/continue footer
                    if slide == 3 {
                        Button {
                            advanceSlide()
                        } label: {
                            HStack(spacing: 6) {
                                Text("Continue")
                                Image(systemName: "chevron.right")
                            }
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 34)
                            .padding(.vertical, 13)
                            .background(XPanTheme.introRed)
                            .clipShape(Capsule())
                        }
                        .padding(.bottom, max(geo.safeAreaInsets.bottom, 24) + 12)
                    } else if slide < 4 {
                        Text("TAP ANYWHERE TO CONTINUE")
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(2.2)
                            .foregroundColor(.white.opacity(0.45))
                            .padding(.bottom, max(geo.safeAreaInsets.bottom, 24) + 18)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if slide != 3 { advanceSlide() }
            }
            .onAppear {
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                    hintBounce = 1.0
                }
            }
        }
    }

    private func advanceSlide() {
        if slide < 4 {
            let next = slide + 1
            if next == 4 {
                AudioHapticsEngine.shared.playClosingChord()
            } else {
                AudioHapticsEngine.shared.playSlideWhoosh(next)
            }
            withAnimation(.easeInOut(duration: 0.34)) {
                slide = next
            }
            if next == 4 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.3) {
                    if slide == 4 { onComplete() }
                }
            }
        } else {
            onComplete()
        }
    }

    // Slide 0: XPan 65:24 Cinema Strip
    private func slide0XPan(w: CGFloat) -> some View {
        let stripW = w - 32
        let stripH = stripW * (24.0 / 65.0)
        return VStack(spacing: 22) {
            tourBadge("XPAN · 65:24", color: XPanTheme.orange)
            Text("Cinematic Panoramic\nStorytelling")
                .font(.system(size: 30, weight: .bold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
            Text("True 65:24 aspect framing with live Metal LUT grading and film-develop shutter choreography.")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            if let img = BundledMedia.image("tour_xpan.jpg") {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: stripW, height: stripH)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(XPanTheme.orange.opacity(0.5), lineWidth: 1.2)
                    )
                    .shadow(color: XPanTheme.orange.opacity(0.25), radius: 18, y: 6)
            }
        }
    }

    // Slide 1: Medium Format 4:3 (Vertical Fitted Pair)
    private func slide1MediumFormat(w: CGFloat) -> some View {
        let pairW = (w - 44) / 2
        let pairH = pairW * 1.05
        return VStack(spacing: 20) {
            tourBadge("MEDIUM FORMAT · 4:3", color: XPanTheme.orange)
            Text("GCam Vertical Control,\nLeica & Hasselblad Soul")
                .font(.system(size: 27, weight: .bold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            HStack(spacing: 12) {
                if let i1 = BundledMedia.image("tour_x2d_1.jpg") {
                    Image(uiImage: i1)
                        .resizable().scaledToFill()
                        .frame(width: pairW, height: pairH)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .offset(y: -10)
                }
                if let i2 = BundledMedia.image("tour_x2d_2.jpg") {
                    Image(uiImage: i2)
                        .resizable().scaledToFill()
                        .frame(width: pairW, height: pairH)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .offset(y: 10)
                }
            }
            .padding(.top, 10)

            Text("One-handed portrait layout with 2D Tone × Color palette, Pro manual dials, and 24 museum frames.")
                .font(.system(size: 13.5))
                .foregroundColor(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
    }

    // Slide 2: 5 Capture Modes (Clean Portrait Vertical Stack)
    private func slide2CaptureModes() -> some View {
        let modes: [(tag: String, color: Color, title: String, desc: String)] = [
            ("FAST", Color(red: 1.0, green: 0.69, blue: 0.125), "Zero-Lag Curtain", "Instant hardware capture for decisive street moments."),
            ("NORMAL", Color(white: 0.90), "LUNA.4I Auto", "EV100 scene tiering with Starlet edge-preserving detail."),
            ("HQ", XPanTheme.orange, "Multi-Frame Detail", "Aligned burst stack for cleaner shadows and crisp micro-texture."),
            ("HQ RAW", XPanTheme.introRed, "DNG + Computational", "12/14-bit RAW capture paired with Leica & XPan grading."),
            ("UP", Color(red: 0.298, green: 0.788, blue: 0.941), "Ultra Pixel + Night", "Super-resolution merge, LUNA Night linear stack & Long Exp.")
        ]

        return VStack(spacing: 12) {
            tourBadge("COMPUTATIONAL OPTICS", color: XPanTheme.introRed)
            Text("5 Specialized Engines")
                .font(.system(size: 27, weight: .bold))
                .foregroundColor(.white)
                .padding(.bottom, 6)

            VStack(spacing: 10) {
                ForEach(modes, id: \.tag) { m in
                    HStack(spacing: 14) {
                        Text(m.tag)
                            .font(.system(size: 11, weight: .heavy))
                            .foregroundColor(.black)
                            .frame(width: 66, height: 26)
                            .background(m.color)
                            .clipShape(Capsule())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.title)
                                .font(.system(size: 14.5, weight: .bold))
                                .foregroundColor(.white)
                            Text(m.desc)
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.62))
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(
                        RoundedRectangle(cornerRadius: 15)
                            .fill(Color(white: 0.11))
                            .overlay(RoundedRectangle(cornerRadius: 15).stroke(Color.white.opacity(0.08), lineWidth: 1))
                    )
                }
            }
            .padding(.horizontal, 22)
        }
    }

    // Slide 3: LUNA.4I Vertical Layout + Interactive Swipe-Up 3-Card Deck
    private func slide3LunaAiDeck(w: CGFloat) -> some View {
        let cardW = min(w * 0.74, 290.0)
        let cardH = cardW * 0.88

        return VStack(spacing: 14) {
            // Header
            HStack(spacing: 0) {
                Text("LUNA")
                    .font(.system(size: 28, weight: .black))
                    .foregroundColor(.white)
                Text(".")
                    .font(.system(size: 32, weight: .black))
                    .foregroundColor(XPanTheme.introRed)
                Text(" 4I")
                    .font(.system(size: 28, weight: .light))
                    .foregroundColor(.white.opacity(0.92))
            }

            // 3 Interactive Filter Pills
            HStack(spacing: 8) {
                ForEach(0..<aiItems.count, id: \.self) { i in
                    Button {
                        AudioHapticsEngine.shared.playCardSwipe(i)
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                            aiCardIdx = i
                        }
                    } label: {
                        Text(aiItems[i].name.replacingOccurrences(of: "LUNA ", with: ""))
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(aiCardIdx == i ? .white : .white.opacity(0.60))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(aiCardIdx == i ? XPanTheme.introRed : Color.white.opacity(0.10))
                            .clipShape(Capsule())
                    }
                }
            }

            Text(aiItems[aiCardIdx].desc)
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.72))
                .multilineTextAlignment(.center)
                .frame(height: 36)
                .padding(.horizontal, 28)

            // Interactive Z-Stacked 3-Card Swipeable Deck
            ZStack {
                ForEach(0..<3, id: \.self) { slot in
                    let idx = (aiCardIdx + (2 - slot)) % 3
                    let depth = 2 - slot // 0 = front, 1 = mid, 2 = back
                    let item = aiItems[idx]

                    ZStack(alignment: .bottomLeading) {
                        if let ui = BundledMedia.image(item.img) {
                            Image(uiImage: ui)
                                .resizable()
                                .scaledToFill()
                                .frame(width: cardW, height: cardH)
                                .clipped()
                        }
                        LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                        HStack {
                            Text(item.name.uppercased())
                                .font(.system(size: 12, weight: .bold))
                                .tracking(1.4)
                                .foregroundColor(.white)
                            Spacer()
                            Text("\(idx + 1) / 3")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.75))
                        }
                        .padding(14)
                    }
                    .frame(width: cardW, height: cardH)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .scaleEffect(1.0 - CGFloat(depth) * 0.065)
                    .rotationEffect(.degrees(Double(depth) * 3.0 + (depth == 0 ? Double(swipeOffset) * 0.03 : 0)))
                    .offset(x: CGFloat(depth) * 14, y: -CGFloat(depth) * 12 + (depth == 0 ? swipeOffset : 0))
                    .opacity(1.0 - Double(depth) * 0.22)
                    .shadow(color: .black.opacity(0.55), radius: 14, y: 6)
                }
            }
            .frame(height: cardH + 34)
            .contentShape(Rectangle())
            .onTapGesture { cycleAiCard() }
            .gesture(
                DragGesture()
                    .onChanged { val in
                        if val.translation.height < 0 {
                            swipeOffset = val.translation.height
                        }
                    }
                    .onEnded { val in
                        if val.translation.height < -42 {
                            cycleAiCard()
                        } else {
                            withAnimation(.spring()) { swipeOffset = 0 }
                        }
                    }
            )

            // Animated Swipe-Up Cue
            HStack(spacing: 6) {
                Image(systemName: "chevron.up.2")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(XPanTheme.introRed)
                    .offset(y: -4 * hintBounce)
                Text("Swipe up or tap card to preview")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.55))
            }
        }
    }

    private func cycleAiCard() {
        let next = (aiCardIdx + 1) % aiItems.count
        AudioHapticsEngine.shared.playCardSwipe(next)
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            swipeOffset = 0
            aiCardIdx = next
        }
    }

    // Slide 4: Closing Minimal Black Screen
    private func slide4Closing() -> some View {
        VStack(spacing: 14) {
            Text("251 Leica, Hasselblad & Film looks.")
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(.white.opacity(0.92))
                .multilineTextAlignment(.center)
            HStack(spacing: 0) {
                Text("Crafted for your lens")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundColor(.white)
                Text(".")
                    .font(.system(size: 30, weight: .black))
                    .foregroundColor(XPanTheme.introRed)
            }
        }
        .padding(.horizontal, 28)
    }

    private func tourBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .heavy))
            .tracking(2.0)
            .foregroundColor(color)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(color.opacity(0.14))
            .overlay(Capsule().stroke(color.opacity(0.45), lineWidth: 1))
            .clipShape(Capsule())
    }
}

// MARK: - In-Camera Vertical Cutscene Overlays

/// Vertically stacked Mode Splash ("REAL DETAILS / With LUNA.4I") — never clips in portrait!
struct VerticalModeSplashOverlay: View {
    let title: String

    var body: some View {
        ZStack {
            Color.black.opacity(0.76)
                .ignoresSafeArea()

            VStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 28, weight: .black))
                    .tracking(3.0)
                    .foregroundColor(.white)

                HStack(spacing: 6) {
                    Text("With")
                        .font(.system(size: 18, weight: .light))
                        .italic()
                        .foregroundColor(.white.opacity(0.75))
                    HStack(spacing: 0) {
                        Text("LUNA")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.white)
                        Text(".")
                            .font(.system(size: 24, weight: .black))
                            .foregroundColor(XPanTheme.orange)
                        Text("4I")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundColor(.white)
                    }
                }

                Text("COMPUTATIONAL OPTICS")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(2.4)
                    .foregroundColor(.white.opacity(0.48))
                    .padding(.top, 2)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Film-Develop Cutscene Overlay (Negative Hold -> Grey Wash -> Positive Reveal -> Fly)
struct FilmDevelopOverlay: View {
    let image: UIImage
    let phase: Int // 1=negative, 2=greyIn, 3=positiveReveal, 4=fly

    var body: some View {
        ZStack {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .colorInvert(active: phase == 1)
                .scaleEffect(phase == 4 ? 0.16 : 1.0)
                .offset(x: phase == 4 ? -110 : 0, y: phase == 4 ? 260 : 0)
                .opacity(phase == 4 ? 0.15 : 1.0)
                .animation(.easeOut(duration: 0.33), value: phase)

            // Exact mid-grey wash rgb(132, 131, 134) from ShutterFxView
            Color(red: 132.0 / 255.0, green: 131.0 / 255.0, blue: 134.0 / 255.0)
                .opacity(phase == 2 ? 0.96 : 0.0)
                .animation(.easeInOut(duration: phase == 2 ? 0.20 : 0.58), value: phase)
        }
        .clipped()
        .allowsHitTesting(false)
    }
}

private extension View {
    @ViewBuilder
    func colorInvert(active: Bool) -> some View {
        if active { self.colorInvert() } else { self }
    }
}

/// HQ / Ultra Pixel Multi-Frame Capture Overlay (5 columns for XPAN, 2x2 grid for 4:3)
struct HqCaptureOverlay: View {
    let isXPan: Bool
    let captured: Int
    let total: Int
    let progress: Double
    let stageLabel: String

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)

            if isXPan {
                // 5 stacked segments along the 90°-rotated 24:65 long axis (center-out [2, 1, 3, 0, 4])
                let segCount = max(1, total)
                let order: [Int] = segCount == 5 ? [2, 1, 3, 0, 4] : Array(0..<segCount)
                VStack(spacing: 1) {
                    ForEach(0..<segCount, id: \.self) { row in
                        let rank = order.firstIndex(of: row) ?? row
                        let done = rank < captured
                        ZStack {
                            Color.black.opacity(done ? 0.05 : 0.45)
                            Text("\(rank + 1)")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundColor(done ? XPanTheme.orange : .white.opacity(0.35))
                        }
                        .overlay(Rectangle().stroke(Color.white.opacity(0.15), lineWidth: 0.5))
                    }
                }
            } else if total == 4 {
                // 2x2 grid for 4-frame capture
                VStack(spacing: 1) {
                    ForEach(0..<2, id: \.self) { r in
                        HStack(spacing: 1) {
                            ForEach(0..<2, id: \.self) { c in
                                let idx = r * 2 + c
                                let done = idx < captured
                                ZStack {
                                    Color.black.opacity(done ? 0.05 : 0.45)
                                    Text("\(idx + 1)")
                                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                                        .foregroundColor(done ? XPanTheme.orange : .white.opacity(0.35))
                                }
                                .overlay(Rectangle().stroke(Color.white.opacity(0.15), lineWidth: 0.5))
                            }
                        }
                    }
                }
            } else {
                // Adaptive horizontal strip for 3-frame (HQ RAW) or 5-frame (12MP UP) bursts
                let segCount = max(1, total)
                HStack(spacing: 1) {
                    ForEach(0..<segCount, id: \.self) { idx in
                        let done = idx < captured
                        ZStack {
                            Color.black.opacity(done ? 0.05 : 0.45)
                            Text("\(idx + 1)")
                                .font(.system(size: 14, weight: .bold, design: .monospaced))
                                .foregroundColor(done ? XPanTheme.orange : .white.opacity(0.35))
                        }
                        .overlay(Rectangle().stroke(Color.white.opacity(0.15), lineWidth: 0.5))
                    }
                }
            }

            VStack {
                Text("\(stageLabel) · \(Int(progress * 100))%")
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.72))
                    .clipShape(Capsule())
                    .padding(.top, 12)

                Spacer()

                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule().fill(XPanTheme.orange)
                            .frame(width: g.size.width * CGFloat(max(0.04, min(1.0, progress))))
                    }
                }
                .frame(height: 3.5)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }
        }
        .allowsHitTesting(false)
    }
}

/// LUNA Night 60-Tick Starfield Countdown Dial (portrait-scaled)
struct LunaNightOverlay: View {
    let remainingSec: Double
    let totalSec: Double
    let framesCount: Int
    let isTripod: Bool
    let stageLabel: String

    @State private var spin: Double = 0

    var body: some View {
        GeometryReader { geo in
            let dialSize = min(geo.size.width * 0.80, max(134, min(geo.size.width, geo.size.height) * 0.48))
            let prog = max(0, min(1, 1.0 - remainingSec / max(1, totalSec)))

            ZStack {
                // Dark starry radial vignette
                RadialGradient(
                    colors: [XPanTheme.orange.opacity(0.16), Color.black.opacity(0.68)],
                    center: .center,
                    startRadius: 20,
                    endRadius: max(geo.size.width, geo.size.height) * 0.65
                )

                // Twinkling dust stars
                Canvas { ctx, size in
                    for i in 0..<32 {
                        let fx = CGFloat((i * 73 + 19) % 100) / 100.0 * size.width
                        let fy = CGFloat((i * 41 + 31) % 100) / 100.0 * size.height
                        let r: CGFloat = (i % 3 == 0) ? 1.8 : 1.1
                        ctx.fill(Path(ellipseIn: CGRect(x: fx, y: fy, width: r, height: r)), with: .color(.white.opacity(0.55)))
                    }
                }

                // 60-tick glowing orange circular dial
                ZStack {
                    ForEach(0..<60, id: \.self) { tick in
                        let active = Double(tick) / 60.0 <= prog
                        Rectangle()
                            .fill(active ? XPanTheme.orange : Color.white.opacity(0.20))
                            .frame(width: tick % 5 == 0 ? 2.2 : 1.2, height: tick % 5 == 0 ? 9 : 5)
                            .offset(y: -dialSize / 2)
                            .rotationEffect(.degrees(Double(tick) * 6.0))
                    }

                    VStack(spacing: 4) {
                        Image(systemName: "moon.stars.fill")
                            .font(.system(size: 16))
                            .foregroundColor(XPanTheme.amber)
                        Text(String(format: "%.1fs", remainingSec))
                            .font(.system(size: 26, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                        Text(isTripod ? "TRIPOD · \(framesCount)F" : "HOLD STEADY · \(framesCount)F")
                            .font(.system(size: 9.5, weight: .bold))
                            .tracking(1.2)
                            .foregroundColor(XPanTheme.orange)
                    }
                }
                .frame(width: dialSize, height: dialSize)

                VStack {
                    Text(stageLabel.uppercased())
                        .font(.system(size: 10.5, weight: .bold))
                        .tracking(1.5)
                        .foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.65))
                        .clipShape(Capsule())
                        .padding(.top, 14)
                    Spacer()
                }
            }
        }
        .allowsHitTesting(false)
    }
}

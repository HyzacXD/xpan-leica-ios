import SwiftUI

// MARK: - Full Vertical Launch Intro & Interactive Onboarding Cutscene

struct VerticalLaunchIntroView: View {
    let onFinish: (CaptureBody) -> Void

    private enum Stage {
        case holdStart
        case logoSuck
        case waveGreeting
        case featureTour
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

    // Stage 2: Launch, Drop, Misty Wave, Floating Gallery & Greeting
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
                case .waveGreeting:
                    waveGreetingStage(w: w, h: h)
                case .featureTour:
                    VerticalFeatureTourView {
                        finishWithBody(AppSettings.shared.body)
                    }
                    .transition(.opacity)
                }

                // Clean top-right Skip button on intro stages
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
                                if !isHolding { beginHold(w: w, h: h) }
                            }
                            .onEnded { _ in
                                cancelHold()
                            }
                    )
            }

            Text("HOLD TO BEGIN")
                .font(.system(size: 13, weight: .bold))
                .tracking(2.8)
                .foregroundColor(.white.opacity(0.86))
            Spacer()
        }
    }

    private func beginHold(w: CGFloat, h: CGFloat) {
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
                startLogoSuckStage(w: w, h: h)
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

    // MARK: - Stage 1: "Auri." Logo Bloom & Magnetic Letter Suck (0.00s - 1.88s)

    private func startLogoSuckStage(w: CGFloat, h: CGFloat) {
        logoTime = 0
        suckSoundPlayed = false
        stage = .logoSuck
        AudioHapticsEngine.shared.playLogoBloom()
        let fontSize = min(w * 0.14, 52.0)
        let start = CFAbsoluteTimeGetCurrent()
        logoTimer?.invalidate()
        logoTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { timer in
            let t = CFAbsoluteTimeGetCurrent() - start
            logoTime = t
            if t >= 1.18 && !suckSoundPlayed {
                suckSoundPlayed = true
                AudioHapticsEngine.shared.playIntroLetterSuck()
            }
            if t >= 1.88 {
                timer.invalidate()
                logoTimer = nil
                startWaveGreetingStage(from: CGPoint(x: w / 2 + fontSize * 0.85, y: h / 2 + fontSize * 0.20))
            }
        }
    }

    private func logoSuckStage(w: CGFloat, h: CGFloat) -> some View {
        let letters = Array("Auri")
        let t = logoTime
        let bloomAlpha = smoothstep(0.05, 0.78, t)
        let bloomScale = 0.94 + 0.06 * bloomAlpha
        let colorMorph = smoothstep(0.82, 1.20, t)
        let dotPulse = t >= 1.18 ? (1.0 + 0.38 * sin(min(1.0, (t - 1.18) / 0.68) * .pi)) : 1.0
        let fontSize = min(w * 0.14, 52.0)
        let dotSize = fontSize * 0.24

        return HStack(spacing: 1) {
            ForEach(Array(letters.enumerated()), id: \.offset) { idx, ch in
                let revIdx = letters.count - 1 - idx
                let suckStart = 1.18 + Double(revIdx) * 0.075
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

            // Signature red dot with centered glow building during suck
            Circle()
                .fill(XPanTheme.introRed)
                .frame(width: dotSize, height: dotSize)
                .scaleEffect(dotPulse)
                .background(
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [XPanTheme.introRed.opacity(0.45 * smoothstep(1.16, 1.78, t)), .clear],
                                center: .center,
                                startRadius: 2,
                                endRadius: 90
                            )
                        )
                        .frame(width: 180, height: 180)
                )
                .opacity(bloomAlpha)
                .offset(y: fontSize * 0.24)
        }
        .scaleEffect(bloomScale)
    }

    // MARK: - Stage 2: Drop Impact, Misty Warm Wave, Portrait Floating Gallery & Greeting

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
        let startDotR = min(w * 0.14, 52.0) * 0.12
        let currentDotR = lt < 0.34 ? (startDotR + (dotR - startDotR) * CGFloat(lt / 0.34)) : dotR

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
                    .frame(width: currentDotR * 2, height: currentDotR * 2)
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

                Text("65:24 Cinema Panorama · 250+ Looks")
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

    private func finishWithBody(_ chosen: CaptureBody) {
        guard !fadeToCamera else { return }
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

// MARK: - 3-Slide Interactive Feature Tour (Portrait-Native)

struct VerticalFeatureTourView: View {
    let onComplete: () -> Void

    @State private var slide = 0
    @State private var didComplete = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    // Top progress indicators
                    HStack(spacing: 6) {
                        ForEach(0..<3, id: \.self) { i in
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
                        default: slide2Closing()
                        }
                    }
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 20)),
                        removal: .opacity.combined(with: .offset(y: -20))
                    ))

                    Spacer(minLength: 16)

                    // Bottom tap/continue footer
                    if slide < 2 {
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
                advanceSlide()
            }
        }
    }

    private func advanceSlide() {
        if slide < 2 {
            let next = slide + 1
            if next == 2 {
                AudioHapticsEngine.shared.playClosingChord()
            } else {
                AudioHapticsEngine.shared.playSlideWhoosh(next)
            }
            withAnimation(.easeInOut(duration: 0.34)) {
                slide = next
            }
            if next == 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.3) {
                    if slide == 2 { completeOnce() }
                }
            }
        } else {
            completeOnce()
        }
    }

    private func completeOnce() {
        guard !didComplete else { return }
        didComplete = true
        onComplete()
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
            Text("Medium Format Depth,\nLeica & Hasselblad Soul")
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

    // Slide 2: Closing Minimal Black Screen
    private func slide2Closing() -> some View {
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

/// Vertically stacked Mode Splash ("REAL DETAILS / With Iro.") — never clips in portrait!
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
                        Text("Iro")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.white)
                        Text(".")
                            .font(.system(size: 24, weight: .black))
                            .foregroundColor(XPanTheme.orange)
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

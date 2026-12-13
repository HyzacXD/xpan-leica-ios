import Foundation
import AVFoundation
import UIKit

final class AudioHapticsEngine {
    static let shared = AudioHapticsEngine()

    private var players: [String: AVAudioPlayer] = [:]
    private var synthPlayers: [AVAudioPlayer] = []
    private var timerLoopPlayer: AVAudioPlayer?

    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let heavyImpact = UIImpactFeedbackGenerator(style: .heavy)
    private let selectionFeedback = UISelectionFeedbackGenerator()

    private init() {
        configureSession()
        lightImpact.prepare()
        mediumImpact.prepare()
        heavyImpact.prepare()
        selectionFeedback.prepare()
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        let cat: AVAudioSession.Category = AppSettings.shared.respectSilentSwitch ? .ambient : .playback
        try? session.setCategory(cat, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    // MARK: - Bundled WAV Playback

    func playWav(_ name: String, volume: Float = 0.85, ignoreSettings: Bool = false) {
        if !ignoreSettings && !AppSettings.shared.soundEnabled { return }
        configureSession()
        if let existing = players[name] {
            existing.currentTime = 0
            existing.volume = volume
            existing.play()
            return
        }
        guard let url = Bundle.module.url(forResource: name, withExtension: "wav", subdirectory: "sfx"),
              let player = try? AVAudioPlayer(contentsOf: url) else { return }
        player.volume = volume
        player.prepareToPlay()
        player.play()
        players[name] = player
    }

    func playShutter(isCurtain: Bool, isX2D: Bool) {
        hapticMedium()
        guard AppSettings.shared.soundEnabled else { return }
        if isCurtain {
            playWav(isX2D ? "x2d_curtain" : "curtain", volume: 0.90)
            if isX2D {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.395) { [weak self] in
                    self?.hapticLight()
                }
            }
            return
        }
        switch AppSettings.shared.shutterSound {
        case .cameraSim:
            playWav("shutter_classic", volume: 0.90)
        case .oppo:
            playWav("shutter_oppo", volume: 0.90)
        case .leicaMech:
            playWav("shutter_leica_mech", volume: 0.92)
        case .leicaModern:
            playWav("shutter_leica_modern", volume: 0.92)
        }
    }

    func playFocusLock() {
        hapticLight()
        guard AppSettings.shared.soundEnabled && AppSettings.shared.focusSoundEnabled else { return }
        playWav("focus_click", volume: 0.55)
    }

    func playFilterTick() {
        hapticSelection()
        guard AppSettings.shared.soundEnabled else { return }
        playWav("filter_tick", volume: 0.40)
    }

    func playLensShutterClose() {
        guard AppSettings.shared.soundEnabled else { return }
        playWav("lens_shutter_close", volume: 0.72)
    }

    func playLensShutterOpen() {
        guard AppSettings.shared.soundEnabled else { return }
        playWav("lens_shutter_open", volume: 0.72)
    }

    func startSelfTimerSound() {
        guard AppSettings.shared.soundEnabled else { return }
        configureSession()
        guard let url = Bundle.module.url(forResource: "selftimer_run", withExtension: "wav", subdirectory: "sfx"),
              let player = try? AVAudioPlayer(contentsOf: url) else { return }
        player.numberOfLoops = -1
        player.volume = 0.65
        player.play()
        timerLoopPlayer = player
    }

    func stopSelfTimerSound() {
        timerLoopPlayer?.stop()
        timerLoopPlayer = nil
    }

    // MARK: - Intro & Cutscene Synthesized SFX (exact port of IntroSfx.kt)

    func playIntroLetterSuck() {
        playWav("sfx_letter_suck", volume: 0.92, ignoreSettings: true)
    }

    func playIntroDotDrop() {
        playWav("sfx_dot_drop", volume: 0.95, ignoreSettings: true)
        hapticHeavy()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.052) { [weak self] in
            self?.hapticLight()
        }
    }

    func playHoldPress() {
        hapticLight()
        playSynthesized(durationSec: 0.036, gain: 0.68) { t, _ in
            let click = (0.55 * sin(2 * .pi * 2650 * t) + 0.35 * sin(2 * .pi * 4400 * t)) * exp(-420 * t)
            let body = 0.55 * sin(2 * .pi * 310 * t) * exp(-145 * t)
            return click + body
        }
    }

    func playHoldComplete() {
        hapticHeavy()
        playSynthesized(durationSec: 0.38, gain: 0.76) { t, dur in
            var s = (sin(2 * .pi * 2800 * t) * 0.4 + sin(2 * .pi * 360 * t) * 0.5) * exp(-140 * t)
            if t > 0.028 {
                let t2 = t - 0.028
                s += (sin(2 * .pi * 3600 * t2) * 0.45 + sin(2 * .pi * 520 * t2) * 0.45) * exp(-110 * t2)
            }
            let freq = 105.0 + 55.0 * (t / dur)
            s += 0.35 * sin(2 * .pi * freq * t) * exp(-7.5 * t)
            return s
        }
    }

    func playLogoBloom() {
        playSynthesized(durationSec: 0.94, gain: 0.48) { t, dur in
            let u = t / dur
            let env = pow(sin(u * .pi), 1.45)
            let shim = 1.0 + 0.08 * sin(2 * .pi * 2.5 * t)
            let notes = [130.81, 196.00, 293.66, 329.63]
            var acc = 0.0
            for f in notes { acc += sin(2 * .pi * f * t) }
            return (acc / 4.0) * env * shim
        }
    }

    func playGreetingReveal() {
        playSynthesized(durationSec: 0.76, gain: 0.50) { t, _ in
            var s = (sin(2 * .pi * 659.25 * t) + 0.35 * sin(2 * .pi * 1318.5 * t)) * exp(-6.2 * t)
            if t > 0.11 {
                let t2 = t - 0.11
                s += (sin(2 * .pi * 987.77 * t2) + 0.35 * sin(2 * .pi * 1975.5 * t2)) * exp(-5.4 * t2)
            }
            return s * 0.55
        }
    }

    func playSlideWhoosh(_ idx: Int) {
        hapticLight()
        let pent = [523.25, 587.33, 659.25, 783.99, 880.00]
        let f1 = pent[abs(idx) % pent.count]
        let f2 = f1 * 1.2599 // major third
        playSynthesized(durationSec: 0.46, gain: 0.48) { t, dur in
            var s = sin(2 * .pi * f1 * t) * exp(-8.0 * t) * 0.5
            if t > 0.052 {
                let t2 = t - 0.052
                s += sin(2 * .pi * f2 * t2) * exp(-7.2 * t2) * 0.5
            }
            let env = sin((t / dur) * .pi)
            return s * env
        }
    }

    func playCardSwipe(_ idx: Int) {
        hapticSelection()
        let notes = [523.25, 659.25, 783.99]
        let f = notes[abs(idx) % notes.count]
        playSynthesized(durationSec: 0.36, gain: 0.50) { t, _ in
            return (sin(2 * .pi * f * t) + 0.3 * sin(2 * .pi * f * 2 * t)) * exp(-9.5 * t)
        }
    }

    func playClosingChord() {
        playSynthesized(durationSec: 1.40, gain: 0.50) { t, dur in
            let env = pow(sin((t / dur) * .pi), 1.3)
            let notes = [220.0, 329.63, 415.30, 493.88, 659.25]
            var acc = 0.0
            for f in notes { acc += sin(2 * .pi * f * t) }
            return (acc / 5.0) * env
        }
    }

    func playModeSelect() {
        hapticHeavy()
        playSynthesized(durationSec: 0.56, gain: 0.68) { t, _ in
            var s = (sin(2 * .pi * 1950 * t) * 0.5 + sin(2 * .pi * 360 * t) * 0.5) * exp(-120 * t)
            if t > 0.036 {
                let t2 = t - 0.036
                s += sin(2 * .pi * 2400 * t2) * 0.5 * exp(-100 * t2)
            }
            s += (sin(2 * .pi * 440 * t) + 0.6 * sin(2 * .pi * 659.25 * t)) * 0.25 * exp(-5.5 * t)
            return s
        }
    }

    private func playSynthesized(durationSec: Double, gain: Double, generator: (Double, Double) -> Double) {
        configureSession()
        let sampleRate = 44100
        let count = Int(Double(sampleRate) * durationSec)
        var pcm = [Int16](repeating: 0, count: count)
        let attackSamples = max(1, Int(0.004 * Double(sampleRate)))
        let releaseSamples = max(1, Int(min(durationSec * 0.35, 0.11) * Double(sampleRate)))

        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            var env = 1.0
            if i < attackSamples {
                env = Double(i) / Double(attackSamples)
            } else if i > count - releaseSamples {
                let u = Double(count - i) / Double(releaseSamples)
                env = 0.5 * (1.0 - cos(.pi * u))
            }
            let raw = tanh(generator(t, durationSec) * gain) * env
            pcm[i] = Int16(max(-32767, min(32767, Int(raw * 32767.0))))
        }

        let wavData = Self.encodeWav(pcm: pcm, sampleRate: sampleRate)
        if let player = try? AVAudioPlayer(data: wavData) {
            player.play()
            synthPlayers.append(player)
            if synthPlayers.count > 6 {
                synthPlayers.removeFirst()
            }
        }
    }

    private static func encodeWav(pcm: [Int16], sampleRate: Int) -> Data {
        let dataBytes = pcm.count * 2
        var data = Data(capacity: 44 + dataBytes)
        func appendU32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func appendU16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8)
        appendU32(UInt32(36 + dataBytes))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // Mono
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))
        appendU16(2)
        appendU16(16)
        data.append(contentsOf: "data".utf8)
        appendU32(UInt32(dataBytes))
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    // MARK: - Haptics

    func hapticLight() { lightImpact.impactOccurred() }
    func hapticMedium() { mediumImpact.impactOccurred() }
    func hapticHeavy() { heavyImpact.impactOccurred() }
    func hapticSelection() { selectionFeedback.selectionChanged() }
}

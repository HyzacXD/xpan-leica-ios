import SwiftUI
import UIKit

// MARK: - Aperture settings store (own UserDefaults key; independent of AppSettings)

@MainActor
final class ApertureSettings: ObservableObject {
    static let shared = ApertureSettings()
    private static let key = "aperture_sim_v1"

    @Published var params: ApertureParams {
        didSet {
            guard params != oldValue else { return }
            var saved = params
            saved.focusX = nil
            saved.focusY = nil
            if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: Self.key) }
            if params.enabled && !oldValue.enabled { ApertureDepthEstimator.shared.preload() }
            if !params.enabled && oldValue.enabled {
                ApertureEngine.shared.resetLiveCaches()
                ApertureDepthEstimator.shared.clearLiDAR()
            }
        }
    }
    @Published private(set) var depthState: ApertureDepthEstimator.State = .idle
    @Published private(set) var usingLiDAR = false

    private init() {
        params = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(ApertureParams.self, from: $0) } ?? ApertureParams()
        ApertureDepthEstimator.shared.onStateChange = { s in
            Task { @MainActor in ApertureSettings.shared.depthState = s }
        }
        ApertureDepthEstimator.shared.onLiDARChange = { on in
            Task { @MainActor in ApertureSettings.shared.usingLiDAR = on }
        }
        if params.enabled { ApertureDepthEstimator.shared.preload() }
    }

    /// Parameters for the renderer; off outside photo mode.
    func active(inPhotoMode photo: Bool) -> ApertureParams {
        photo ? params : ApertureParams()
    }

    func setFocus(_ pt: CGPoint, in size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        params.focusX = max(0, min(1, Double(pt.x / size.width)))
        params.focusY = max(0, min(1, Double(pt.y / size.height)))
    }

    func clearFocus() {
        params.focusX = nil
        params.focusY = nil
    }
}

// MARK: - Dock button (sits where the Long Exposure mode menu lives)

struct ApertureDockButton: View {
    let params: ApertureParams
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 13, weight: .bold))
                Text(params.enabled ? params.fLabel : "ƒ")
                    .font(.system(size: 12, weight: .black))
                    .lineLimit(1)
                Image(systemName: "chevron.up")
                    .font(.system(size: 8.5, weight: .bold))
                    .opacity(0.85)
            }
            .foregroundColor(.white.opacity(params.enabled ? 1 : 0.86))
            .padding(.horizontal, 11)
            .frame(height: 42)
            .background(
                Capsule().fill(
                    params.enabled
                        ? AnyShapeStyle(LinearGradient(colors: [XPanTheme.orange, Color(red: 0.89, green: 0.36, blue: 0.05)], startPoint: .top, endPoint: .bottom))
                        : AnyShapeStyle(Color(white: 0.14).opacity(0.92))
                )
            )
            .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1).allowsHitTesting(false))
            .contentShape(Capsule())
        }
        .accessibilityLabel("Aperture")
        .accessibilityValue(params.enabled ? "\(params.fLabel), \(params.style.title)" : "Off")
    }
}

// MARK: - Bottom sheet

struct ApertureSheet: View {
    @ObservedObject var settings: ApertureSettings
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Capsule()
                .fill(Color.white.opacity(0.28))
                .frame(width: 40, height: 4)
                .padding(.top, 8)
            ApertureControlsView(p: $settings.params, depthState: settings.depthState, usingLiDAR: settings.usingLiDAR, onClose: onClose)
        }
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity)
        .background(Color(red: 0.07, green: 0.07, blue: 0.085).opacity(0.97))
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22))
        .gesture(DragGesture(minimumDistance: 24).onEnded { if $0.translation.height > 60 { onClose() } })
    }
}

/// All aperture controls; shared by the camera sheet and the Lab.
struct ApertureControlsView: View {
    @Binding var p: ApertureParams
    let depthState: ApertureDepthEstimator.State
    var usingLiDAR = false
    var onClose: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
            header
            fStopDial
            groupTabs
            styleStrip
            VStack(spacing: 4) {
                slider("Starburst", \.starburst, 0...1) { "\(Int(($0 * 100).rounded()))" }
                Text("Rays on lamps and small lights in dim scenes")
                    .font(.system(size: 10)).foregroundColor(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                slider("Cat's Eye", \.catEye, 0...1) { "\(Int(($0 * 100).rounded()))" }
                slider("Rotation", \.rotationDeg, -90...90) { "\(Int($0.rounded()))°" }
            }
            .padding(.horizontal, 16)
        }
    }

    private var status: String {
        guard p.enabled else { return "Slide to turn on" }
        switch depthState {
        case .loading: return "Preparing depth model…"
        case .failed: return "Depth unavailable: starbursts only"
        default: return "\(p.style.title) · \(usingLiDAR ? "LiDAR + AI depth" : "AI depth")"
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Aperture").font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                Text(status).font(.system(size: 10.5, weight: .medium)).foregroundColor(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer()
            pill(p.creative ? "CREATIVE" : "AUTO", active: p.creative) { p.creative.toggle() }
                .accessibilityHint("Creative keeps the blade shape and starbursts at every ƒ-stop")
            pill(p.enabled ? "ON" : "OFF", active: p.enabled) { p.enabled.toggle() }
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                }
                .accessibilityLabel("Close")
            }
        }
        .padding(.horizontal, 16)
    }

    private var fStopDial: some View {
        VStack(spacing: 4) {
            Text(p.fLabel)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(p.enabled ? XPanTheme.amber : .white.opacity(0.6))
                .accessibilityHidden(true)
            ApertureRuler(fStop: p.fStop) { f in
                var next = p
                next.fStop = f
                next.enabled = true
                p = next
            }
            .frame(height: 46)
            .opacity(p.enabled ? 1 : 0.6)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.16),
                                         .init(color: .black, location: 0.84), .init(color: .clear, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
            .overlay(alignment: .bottom) {
                Capsule()
                    .fill(XPanTheme.orange)
                    .frame(width: 3, height: 26)
                    .allowsHitTesting(false)
            }
        }
    }

    private var groupTabs: some View {
        HStack(spacing: 6) {
            ForEach(ApertureStyleGroup.allCases) { g in
                pill(g.rawValue.uppercased(), active: p.style.group == g) {
                    if p.style.group != g, let first = ApertureStyle.allCases.first(where: { $0.group == g }) { select(first) }
                }
            }
            Spacer()
        }
        .padding(.horizontal, 16)
    }

    private var styleStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ApertureStyle.allCases.filter { $0.group == p.style.group }) { s in
                    let on = p.style == s
                    Button { select(s) } label: {
                        VStack(spacing: 5) {
                            Image(uiImage: ApertureIcon.image(for: s))
                                .resizable()
                                .renderingMode(.template)
                                .frame(width: 34, height: 34)
                                .foregroundColor(on ? XPanTheme.amber : .white.opacity(0.8))
                            Text(s.title)
                                .font(.system(size: 10, weight: on ? .bold : .medium))
                                .foregroundColor(.white.opacity(on ? 1 : 0.75))
                                .lineLimit(1)
                        }
                        .frame(width: 76, height: 66)
                        .background(Color.white.opacity(on ? 0.14 : 0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(on ? XPanTheme.orange : .clear, lineWidth: 1.4))
                    }
                    .accessibilityLabel(s.title)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func select(_ s: ApertureStyle) {
        AudioHapticsEngine.shared.playFilterTick()
        p.style = s
        p.enabled = true
    }

    private func pill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            AudioHapticsEngine.shared.playFilterTick()
            action()
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .black))
                .foregroundColor(active ? .black : .white.opacity(0.85))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(active ? XPanTheme.orange : Color.white.opacity(0.10))
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
    }

    private func slider(_ label: String, _ path: WritableKeyPath<ApertureParams, Double>, _ range: ClosedRange<Double>,
                        format: @escaping (Double) -> String) -> some View {
        HStack {
            Text(label).font(.system(size: 11.5)).foregroundColor(.white.opacity(0.8)).frame(width: 72, alignment: .leading)
            Slider(value: Binding(get: { p[keyPath: path] }, set: { p[keyPath: path] = $0 }), in: range)
                .tint(XPanTheme.orange)
                .accessibilityLabel(label)
            Text(format(p[keyPath: path]))
                .font(.system(size: 11, design: .monospaced)).foregroundColor(.white)
                .frame(width: 40, alignment: .trailing)
        }
    }
}

/// Style icons drawn from the very masks the renderer uses.
@MainActor
private enum ApertureIcon {
    private static var cache: [ApertureStyle: UIImage] = [:]

    static func image(for s: ApertureStyle) -> UIImage {
        if let c = cache[s] { return c }
        let n = 102
        let mask = ApertureMask.bake(spec: s.spec, roundness: s.spec.roundness, rotation: 0, size: n)
        let rgba = mask.flatMap { [$0, $0, $0, $0] }
        var img = UIImage()
        if let provider = CGDataProvider(data: Data(rgba) as CFData),
           let cg = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            img = UIImage(cgImage: cg)
        }
        cache[s] = img
        return img
    }
}

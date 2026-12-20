import SwiftUI
import UIKit

// MARK: - ƒ-stop ruler: fixed centre needle, the scale slides underneath (like the depth control in Photos)

struct ApertureRuler: UIViewRepresentable {
    let fStop: Double
    /// Called only for changes the user makes.
    let onChange: (Double) -> Void

    func makeUIView(context: Context) -> ApertureRulerView {
        let v = ApertureRulerView()
        v.onChange = onChange
        v.show(fStop)
        return v
    }

    func updateUIView(_ v: ApertureRulerView, context: Context) {
        v.onChange = onChange
        v.show(fStop)
    }
}

final class ApertureRulerView: UIScrollView, UIScrollViewDelegate {
    private static let spacing: CGFloat = 58 // points between neighbouring stops
    private static let height: CGFloat = 46

    var onChange: ((Double) -> Void)?
    private let scale = ScaleView()
    private var value = 2.0
    private var position = 0.0
    private var userDriven = false
    private var laidOutWidth: CGFloat = 0

    init() {
        super.init(frame: .zero)
        showsHorizontalScrollIndicator = false
        alwaysBounceHorizontal = true
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        delegate = self
        scale.spacing = Self.spacing
        addSubview(scale)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "Aperture"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: Self.height) }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.width != laidOutWidth else { return }
        laidOutWidth = bounds.width
        let length = CGFloat(ApertureRulerScale.maxPosition) * Self.spacing
        contentSize = CGSize(width: length, height: Self.height)
        contentInset = UIEdgeInsets(top: 0, left: bounds.width / 2, bottom: 0, right: bounds.width / 2)
        scale.frame = CGRect(x: -ScaleView.margin, y: 0, width: length + 2 * ScaleView.margin, height: Self.height)
        contentOffset = CGPoint(x: offset(position), y: 0)
    }

    /// Follows a value set elsewhere; ignored while the user is moving the ruler.
    func show(_ f: Double) {
        guard !userDriven else { return }
        accessibilityValue = "f \(f)"
        // The ruler may rest between two displayed values, so only move when the value really differs
        guard f != value || laidOutWidth == 0 else { return }
        value = f
        position = ApertureRulerScale.position(of: f)
        if laidOutWidth > 0 { contentOffset = CGPoint(x: offset(position), y: 0) }
    }

    private func offset(_ p: Double) -> CGFloat { CGFloat(p) * Self.spacing - bounds.width / 2 }

    private func animate(to p: Double) {
        let x = offset(p)
        guard abs(x - contentOffset.x) > 0.5 else {
            onChange?(value) // already there: still counts as choosing it
            return
        }
        userDriven = true
        setContentOffset(CGPoint(x: x, y: 0), animated: true)
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = Double(g.location(in: self).x / Self.spacing)
        animate(to: max(0, min(ApertureRulerScale.maxPosition, p.rounded())))
    }

    override func accessibilityIncrement() { animate(to: min(ApertureRulerScale.maxPosition, (position + 0.01).rounded(.down) + 1)) }
    override func accessibilityDecrement() { animate(to: max(0, (position - 0.01).rounded(.up) - 1)) }

    // MARK: Scrolling

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { userDriven = true }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard userDriven else { return }
        let p = ApertureRulerScale.position(scrolled: Double((contentOffset.x + bounds.width / 2) / Self.spacing))
        if ApertureRulerScale.crossesStop(from: position, to: p) { AudioHapticsEngine.shared.hapticSelection() }
        position = p
        let f = ApertureRulerScale.fStop(at: p)
        accessibilityValue = "f \(f)"
        if f != value {
            value = f
            onChange?(f)
        }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        let p = Double((targetContentOffset.pointee.x + bounds.width / 2) / Self.spacing)
        targetContentOffset.pointee.x = offset(ApertureRulerScale.settled(p))
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { finish() } }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finish() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { finish() }

    private func finish() {
        guard !isDragging else { return }
        userDriven = false
        onChange?(value)
    }

    // MARK: Drawing

    private final class ScaleView: UIView {
        static let margin: CGFloat = 30 // room for the end labels
        var spacing: CGFloat = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            isUserInteractionEnabled = false
            contentMode = .redraw
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func draw(_ rect: CGRect) {
            let stops = ApertureParams.stops
            let font = UIFont.systemFont(ofSize: 11, weight: .semibold)
            for i in stops.indices {
                let x = Self.margin + CGFloat(i) * spacing
                tick(x, height: 16, alpha: 0.95)
                let text = ApertureRulerScale.label(stops[i]) as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white.withAlphaComponent(0.8)]
                let size = text.size(withAttributes: attrs)
                text.draw(at: CGPoint(x: x - size.width / 2, y: 4), withAttributes: attrs)
                guard i < stops.count - 1 else { continue }
                for k in 1..<5 { tick(x + spacing * CGFloat(k) / 5, height: 9, alpha: 0.38) }
            }
        }

        private func tick(_ x: CGFloat, height h: CGFloat, alpha: CGFloat) {
            UIColor.white.withAlphaComponent(alpha).setFill()
            UIBezierPath(roundedRect: CGRect(x: x - 0.75, y: bounds.height - h, width: 1.5, height: h), cornerRadius: 0.75).fill()
        }
    }
}

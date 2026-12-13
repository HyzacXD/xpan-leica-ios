import Foundation
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics

final class FrameRenderer {
    static let shared = FrameRenderer()

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private init() {}

    // MARK: - Optional LUNA Corner Badge (from PhotoProcessor.kt)

    func drawLunaCornerBadge(on photo: UIImage, text: String) -> UIImage {
        let size = photo.size
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
            photo.draw(in: CGRect(origin: .zero, size: size))
            let base = min(size.width, size.height)
            let fontSize = max(14, base * 0.024)
            let pad = max(14, base * 0.028)
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.65)
            shadow.shadowBlurRadius = fontSize * 0.3
            shadow.shadowOffset = CGSize(width: 0, height: 1)

            let attr = NSMutableAttributedString()
            let clean = text.isEmpty ? "LUNA." : text
            if let dotIdx = clean.firstIndex(of: ".") {
                let before = String(clean[..<dotIdx])
                let after = String(clean[clean.index(after: dotIdx)...])
                attr.append(NSAttributedString(string: before, attributes: [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.92),
                    .kern: fontSize * 0.10,
                    .shadow: shadow
                ]))
                attr.append(NSAttributedString(string: ".", attributes: [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .black),
                    .foregroundColor: UIColor(red: 0.957, green: 0.482, blue: 0.125, alpha: 1),
                    .shadow: shadow
                ]))
                if !after.isEmpty {
                    attr.append(NSAttributedString(string: after, attributes: [
                        .font: UIFont.systemFont(ofSize: fontSize * 0.78, weight: .medium),
                        .foregroundColor: UIColor.white.withAlphaComponent(0.84),
                        .kern: fontSize * 0.06,
                        .shadow: shadow
                    ]))
                }
            } else {
                attr.append(NSAttributedString(string: clean, attributes: [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.92),
                    .shadow: shadow
                ]))
            }
            attr.draw(at: CGPoint(x: pad, y: pad))
        }
    }

    // MARK: - Unified 24-Style Frame / Watermark Composer

    func applyFrame(
        to photo: UIImage,
        style: FrameStyle,
        exif: ExifMetadata,
        filterName: String,
        customDeviceName: String = "",
        customSubtitle: String = "",
        masterLensName: String = "SUMMILUX-M 1:1.4/35 ASPH."
    ) -> UIImage {
        if style == .none { return photo }

        let pw = photo.size.width
        let ph = photo.size.height
        let baseDim = max(pw, ph)
        let dev = customDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? exif.deviceLabel
            : customDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = customSubtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "XPAN LEICA · \(filterName.uppercased())"
            : customSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = exif.specLine
        let date = exif.dateLabel
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1

        switch style {
        case .none:
            return photo

        // 1. Leica Classic White (leica/1 White & XPan-Mode 6)
        case .leicaClassicWhite:
            return renderLeicaBottomBar(
                photo: photo, dev: dev, sub: sub, spec: spec, date: date,
                dark: false, frosted: false, gold: false, limited: false
            )

        // 2. Leica Film Dark (leica/1 Dark & XPan-Mode 7)
        case .leicaFilmDark:
            let m = max(10, (baseDim * 0.024).rounded())
            let bottom = max(72, (baseDim * 0.115).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + m + bottom)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor(red: 0.067, green: 0.067, blue: 0.075, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: m, y: m, width: pw, height: ph))
                let by = m + ph
                let pad = size.width * 0.036
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: size.width / 2, y: by + bottom * 0.52), radius: bottom * 0.25)
                drawText(dev, at: CGPoint(x: pad, y: by + bottom * 0.26), size: bottom * 0.20, weight: .bold, color: UIColor(white: 0.95, alpha: 1))
                drawText(sub, at: CGPoint(x: pad, y: by + bottom * 0.57), size: bottom * 0.115, weight: .regular, color: UIColor(white: 0.56, alpha: 1), kern: bottom * 0.018)
                drawRightText(spec, rightX: size.width - pad, y: by + bottom * 0.29, size: bottom * 0.15, weight: .bold, color: UIColor(white: 0.92, alpha: 1))
                drawRightText(date, rightX: size.width - pad, y: by + bottom * 0.57, size: bottom * 0.115, weight: .regular, color: UIColor(white: 0.50, alpha: 1))
            }

        // 3. Leica Frosted Light Blur (leica/1 Light Blur)
        case .leicaBlurLight:
            return renderLeicaBottomBar(
                photo: photo, dev: dev, sub: sub, spec: spec, date: date,
                dark: false, frosted: true, gold: false, limited: false
            )

        // 4. Leica Frosted Dark Blur (leica/1 Dark Blur)
        case .leicaBlurDark:
            return renderLeicaBottomBar(
                photo: photo, dev: dev, sub: sub, spec: spec, date: date,
                dark: true, frosted: true, gold: false, limited: false
            )

        // 5. Leica Limited Edition (leica/2)
        case .leicaLimited:
            return renderLeicaBottomBar(
                photo: photo, dev: dev, sub: "LIMITED EDITION · LEICA OPTICS", spec: spec, date: date,
                dark: false, frosted: false, gold: false, limited: true
            )

        // 6. Leica Technical EXIF Grid (leica/4)
        case .leicaExifGrid:
            let m = max(8, (baseDim * 0.018).rounded())
            let bottom = max(84, (baseDim * 0.125).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + m + bottom)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: m, y: m, width: pw, height: ph))
                let by = m + ph
                let pad = m + pw * 0.025
                // Top row: Device + Leica Red Dot + Date
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: pad + bottom * 0.17, y: by + bottom * 0.28), radius: bottom * 0.15)
                drawText(dev.uppercased(), at: CGPoint(x: pad + bottom * 0.42, y: by + bottom * 0.17), size: bottom * 0.17, weight: .bold, color: UIColor(white: 0.08, alpha: 1), kern: 1.0)
                drawRightText(date, rightX: size.width - pad, y: by + bottom * 0.20, size: bottom * 0.12, weight: .medium, color: UIColor(white: 0.48, alpha: 1))
                // Divider rule
                rc.cgContext.setStrokeColor(UIColor(white: 0.85, alpha: 1).cgColor)
                rc.cgContext.setLineWidth(max(1, bottom * 0.012))
                rc.cgContext.move(to: CGPoint(x: pad, y: by + bottom * 0.50))
                rc.cgContext.addLine(to: CGPoint(x: size.width - pad, y: by + bottom * 0.50))
                rc.cgContext.strokePath()
                // 4-column technical EXIF grid
                let cols: [(String, String)] = [
                    ("FOCAL", exif.focalString),
                    ("APERTURE", exif.apertureString),
                    ("SHUTTER", exif.shutterString),
                    ("ISO", exif.isoString)
                ]
                let colW = (size.width - 2 * pad) / 4.0
                for (i, item) in cols.enumerated() {
                    let cx = pad + CGFloat(i) * colW
                    drawText(item.0, at: CGPoint(x: cx, y: by + bottom * 0.57), size: bottom * 0.095, weight: .semibold, color: UIColor(white: 0.54, alpha: 1), kern: 1.2)
                    drawText(item.1, at: CGPoint(x: cx, y: by + bottom * 0.72), size: bottom * 0.155, weight: .bold, color: UIColor(white: 0.10, alpha: 1))
                }
            }

        // 7. Leica Vertical Side Border (leica/5)
        case .leicaVerticalSide:
            let side = max(68, (baseDim * 0.095).rounded())
            let size = CGSize(width: pw + side, height: ph)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: 0, y: 0, width: pw, height: ph))
                let ctx = rc.cgContext
                let midX = pw + side * 0.5
                drawLeicaBadge(in: ctx, center: CGPoint(x: midX, y: side * 0.55), radius: side * 0.24)
                // Rotated vertical typography along right strip
                ctx.saveGState()
                ctx.translateBy(x: midX, y: ph * 0.55)
                ctx.rotate(by: .pi / 2)
                let titleAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: side * 0.21, weight: .bold),
                    .foregroundColor: UIColor(white: 0.10, alpha: 1),
                    .kern: side * 0.03
                ]
                let specAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: side * 0.14, weight: .medium),
                    .foregroundColor: UIColor(white: 0.48, alpha: 1),
                    .kern: side * 0.02
                ]
                let tStr = "\(dev.uppercased())  ·  \(spec)" as NSString
                let tSz = tStr.size(withAttributes: titleAttr)
                tStr.draw(at: CGPoint(x: -tSz.width / 2, y: -side * 0.24), withAttributes: titleAttr)
                let dStr = date as NSString
                let dSz = dStr.size(withAttributes: specAttr)
                dStr.draw(at: CGPoint(x: -dSz.width / 2, y: side * 0.04), withAttributes: specAttr)
                ctx.restoreGState()
            }

        // 8. Leica Master Lens (leica/88 — Summilux / APO-Summicron)
        case .leicaMasterLens:
            let strip = max(72, (baseDim * 0.11).rounded())
            let size = CGSize(width: pw, height: ph + strip)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor(red: 0.055, green: 0.055, blue: 0.062, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: 0, y: 0, width: pw, height: ph))
                let pad = pw * 0.034
                // Top accent red hairline
                rc.cgContext.setFillColor(UIColor(red: 0.886, green: 0.106, blue: 0.137, alpha: 1).cgColor)
                rc.cgContext.fill(CGRect(x: pad, y: ph + strip * 0.14, width: pw * 0.06, height: max(2, strip * 0.028)))
                drawText(masterLensName.uppercased(), at: CGPoint(x: pad, y: ph + strip * 0.26), size: strip * 0.21, weight: .bold, color: .white, kern: strip * 0.025)
                drawText("\(dev)  ·  \(spec)", at: CGPoint(x: pad, y: ph + strip * 0.58), size: strip * 0.13, weight: .regular, color: UIColor(white: 0.62, alpha: 1), kern: strip * 0.015)
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: pw - pad - strip * 0.26, y: ph + strip * 0.50), radius: strip * 0.26)
            }

        // 9. Leica Top-Center Classic (leica/91)
        case .leicaTopCenter:
            let m = max(8, (baseDim * 0.022).rounded())
            let top = max(62, (baseDim * 0.095).rounded())
            let bottom = max(48, (baseDim * 0.072).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + top + bottom)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: m, y: top, width: pw, height: ph))
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: size.width / 2, y: top * 0.42), radius: top * 0.22)
                drawCenteredText(dev.uppercased(), centerX: size.width / 2, y: top * 0.68, size: top * 0.17, weight: .semibold, color: UIColor(white: 0.10, alpha: 1), kern: top * 0.03)
                drawCenteredText("\(spec)   ·   \(date)", centerX: size.width / 2, y: top + ph + bottom * 0.34, size: bottom * 0.24, weight: .medium, color: UIColor(white: 0.42, alpha: 1), kern: bottom * 0.02)
            }

        // 10. Leica Gold Edition (leica/111, #E6A54F)
        case .leicaGoldEdition:
            return renderLeicaBottomBar(
                photo: photo, dev: dev, sub: "LEICA GOLD EDITION · \(filterName.uppercased())", spec: spec, date: date,
                dark: true, frosted: false, gold: true, limited: true
            )

        // 11. Leica Live Moment (leica_17u/1747999 — corner brackets)
        case .leicaLiveMoment:
            let m = max(14, (baseDim * 0.032).rounded())
            let top = max(50, (baseDim * 0.070).rounded())
            let bottom = max(72, (baseDim * 0.105).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + top + bottom)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor(red: 0.965, green: 0.961, blue: 0.949, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                // Corner viewfinder brackets
                let ctx = rc.cgContext
                let bk = max(14, baseDim * 0.022)
                let lw = max(1.8, baseDim * 0.0024)
                ctx.setStrokeColor(UIColor(white: 0.18, alpha: 0.75).cgColor)
                ctx.setLineWidth(lw)
                let inset: CGFloat = m * 0.42
                let corners: [(CGPoint, CGFloat, CGFloat)] = [
                    (CGPoint(x: inset, y: inset), 1, 1),
                    (CGPoint(x: size.width - inset, y: inset), -1, 1),
                    (CGPoint(x: inset, y: size.height - inset), 1, -1),
                    (CGPoint(x: size.width - inset, y: size.height - inset), -1, -1)
                ]
                for (pt, dx, dy) in corners {
                    ctx.move(to: CGPoint(x: pt.x + dx * bk, y: pt.y))
                    ctx.addLine(to: pt)
                    ctx.addLine(to: CGPoint(x: pt.x, y: pt.y + dy * bk))
                }
                ctx.strokePath()
                drawCenteredText("LIVE MOMENT  ·  LEICA OPTICS", centerX: size.width / 2, y: top * 0.36, size: top * 0.24, weight: .semibold, color: UIColor(white: 0.25, alpha: 1), kern: top * 0.06)
                photo.draw(in: CGRect(x: m, y: top, width: pw, height: ph))
                let by = top + ph
                drawLeicaBadge(in: ctx, center: CGPoint(x: m + bottom * 0.22, y: by + bottom * 0.50), radius: bottom * 0.20)
                drawText(dev, at: CGPoint(x: m + bottom * 0.54, y: by + bottom * 0.25), size: bottom * 0.21, weight: .bold, color: UIColor(white: 0.10, alpha: 1))
                drawText(filterName.uppercased(), at: CGPoint(x: m + bottom * 0.54, y: by + bottom * 0.56), size: bottom * 0.125, weight: .medium, color: UIColor(white: 0.48, alpha: 1), kern: 1.0)
                drawRightText(spec, rightX: size.width - m, y: by + bottom * 0.28, size: bottom * 0.16, weight: .bold, color: UIColor(white: 0.12, alpha: 1))
                drawRightText(date, rightX: size.width - m, y: by + bottom * 0.56, size: bottom * 0.125, weight: .regular, color: UIColor(white: 0.48, alpha: 1))
            }

        // 12. Hasselblad Classic White (XPan-Mode 0)
        case .hasselbladClassic:
            let m = max(6, (baseDim * 0.016).rounded())
            let top = max(48, (baseDim * 0.080).rounded())
            let bottom = max(64, (baseDim * 0.115).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + top + bottom)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: m, y: top, width: pw, height: ph))
                drawHasselbladWordmark(centeredAt: CGPoint(x: size.width / 2, y: top / 2), height: top * 0.29, color: UIColor(white: 0.07, alpha: 1))
                drawCenteredText(dev, centerX: size.width / 2, y: top + ph + bottom * 0.20, size: bottom * 0.21, weight: .medium, color: UIColor(white: 0.10, alpha: 1))
                drawCenteredText(spec, centerX: size.width / 2, y: top + ph + bottom * 0.56, size: bottom * 0.135, weight: .regular, color: UIColor(white: 0.45, alpha: 1))
            }

        // 13. XPAN Gallery Mat (XPan-Mode 1)
        case .xpanGalleryMat:
            let side = max(20, (baseDim * 0.064).rounded())
            let top = max(56, (baseDim * 0.125).rounded())
            let bottom = max(60, (baseDim * 0.131).rounded())
            let size = CGSize(width: pw + 2 * side, height: ph + top + bottom)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: side, y: top, width: pw, height: ph))
                // XPAN dark logo top-left
                if let logo = BundledMedia.image("xpan_logo_dark.png") {
                    let lh = top * 0.34
                    let lw = lh * (logo.size.width / max(1, logo.size.height))
                    logo.draw(in: CGRect(x: side, y: (top - lh) / 2, width: lw, height: lh))
                } else {
                    drawText("XPAN", at: CGPoint(x: side, y: top * 0.34), size: top * 0.28, weight: .black, color: UIColor(white: 0.08, alpha: 1), kern: top * 0.05)
                }
                // Device bottom-left, HASSELBLAD bottom-right
                let by = top + ph
                drawText(dev, at: CGPoint(x: side, y: by + bottom * 0.32), size: bottom * 0.18, weight: .semibold, color: UIColor(white: 0.12, alpha: 1))
                drawText(spec, at: CGPoint(x: side, y: by + bottom * 0.56), size: bottom * 0.12, weight: .regular, color: UIColor(white: 0.48, alpha: 1))
                drawHasselbladWordmark(rightAlignedAt: CGPoint(x: size.width - side, y: by + bottom * 0.50), height: bottom * 0.22, color: UIColor(white: 0.08, alpha: 1))
            }

        // 14. Hasselblad Strip (XPan-Mode 2)
        case .hasselbladStrip:
            let strip = max(52, (baseDim * 0.080).rounded())
            let size = CGSize(width: pw, height: ph + strip)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: 0, y: 0, width: pw, height: ph))
                let pad = pw * 0.030
                let devAttr: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: strip * 0.25, weight: .bold), .foregroundColor: UIColor(white: 0.07, alpha: 1)]
                let devSz = (dev as NSString).size(withAttributes: devAttr)
                (dev as NSString).draw(at: CGPoint(x: pad, y: ph + (strip - devSz.height) / 2), withAttributes: devAttr)

                drawHasselbladWordmark(rightAlignedAt: CGPoint(x: pw - pad, y: ph + strip * 0.32), height: strip * 0.20, color: UIColor(white: 0.07, alpha: 1))
                let specAttr: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: strip * 0.13), .foregroundColor: UIColor(white: 0.35, alpha: 1)]
                let specSz = (spec as NSString).size(withAttributes: specAttr)
                (spec as NSString).draw(at: CGPoint(x: pw - pad - specSz.width, y: ph + strip * 0.56), withAttributes: specAttr)

                let dotR = strip * 0.065
                rc.cgContext.setFillColor(UIColor(red: 0.957, green: 0.482, blue: 0.125, alpha: 1).cgColor)
                rc.cgContext.fillEllipse(in: CGRect(x: pw - pad - specSz.width - strip * 0.16 - dotR, y: ph + strip * 0.56 + specSz.height / 2 - dotR, width: dotR * 2, height: dotR * 2))
            }

        // 15. Hasselblad In-Image Device | Logo (XPan-Mode 3)
        case .hasselbladInImage:
            let size = CGSize(width: pw, height: ph)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                photo.draw(in: CGRect(origin: .zero, size: size))
                let h = max(24, baseDim * 0.030)
                let y = ph - h * 1.9
                let label = "\(dev)   |   HASSELBLAD"
                drawCenteredText(label, centerX: pw / 2, y: y, size: h * 0.62, weight: .semibold, color: .white, kern: h * 0.06, shadow: true)
            }

        // 16. Hasselblad Logo Only — Create to Inspire (XPan-Mode 4)
        case .hasselbladLogoOnly:
            let size = CGSize(width: pw, height: ph)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                photo.draw(in: CGRect(origin: .zero, size: size))
                let h = max(26, baseDim * 0.032)
                if let tag = BundledMedia.image("hb_wordmark_tag.png") {
                    let th = h * 1.45
                    let tw = th * (tag.size.width / max(1, tag.size.height))
                    tag.draw(in: CGRect(x: (pw - tw) / 2, y: ph - th - h * 0.8, width: tw, height: th))
                } else {
                    drawCenteredText("HASSELBLAD", centerX: pw / 2, y: ph - h * 2.4, size: h * 0.72, weight: .bold, color: .white, kern: h * 0.16, shadow: true)
                    drawCenteredText("CREATE TO INSPIRE", centerX: pw / 2, y: ph - h * 1.45, size: h * 0.36, weight: .medium, color: UIColor.white.withAlphaComponent(0.85), kern: h * 0.14, shadow: true)
                }
            }

        // 17. Ambient Color Blur Frame (XPan-Mode 5)
        case .ambientColorBlur:
            let m = max(14, (baseDim * 0.038).rounded())
            let top = max(56, (baseDim * 0.095).rounded())
            let bottom = max(72, (baseDim * 0.125).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + top + bottom)
            let blurredBg = makeAmbientBlurBackground(from: photo, size: size, dark: false)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                if let bg = blurredBg {
                    bg.draw(in: CGRect(origin: .zero, size: size))
                } else {
                    UIColor(white: 0.12, alpha: 1).setFill()
                    rc.fill(CGRect(origin: .zero, size: size))
                }
                // Subtle gradient veil for readability
                let grad = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: [UIColor.black.withAlphaComponent(0.15).cgColor, UIColor.black.withAlphaComponent(0.45).cgColor] as CFArray,
                    locations: [0, 1]
                )!
                rc.cgContext.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
                // Drop shadow under framed photo
                rc.cgContext.saveGState()
                rc.cgContext.setShadow(offset: CGSize(width: 0, height: baseDim * 0.008), blur: baseDim * 0.022, color: UIColor.black.withAlphaComponent(0.45).cgColor)
                photo.draw(in: CGRect(x: m, y: top, width: pw, height: ph))
                rc.cgContext.restoreGState()

                drawHasselbladWordmark(centeredAt: CGPoint(x: size.width / 2, y: top * 0.50), height: top * 0.28, color: .white)
                drawCenteredText(dev, centerX: size.width / 2, y: top + ph + bottom * 0.22, size: bottom * 0.21, weight: .semibold, color: .white, shadow: true)
                drawCenteredText(spec, centerX: size.width / 2, y: top + ph + bottom * 0.56, size: bottom * 0.135, weight: .regular, color: UIColor.white.withAlphaComponent(0.84), shadow: true)
            }

        // 18. 35mm Sprocket Film Strip (leica.apk film/12)
        case .film35mmSprocket:
            let strip = max(56, (baseDim * 0.088).rounded())
            let side = max(12, (baseDim * 0.020).rounded())
            let size = CGSize(width: pw + 2 * side, height: ph + 2 * strip)
            let kodakGold = UIColor(red: 0.957, green: 0.792, blue: 0.196, alpha: 1) // #F4CA32
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor(red: 0.045, green: 0.045, blue: 0.050, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: side, y: strip, width: pw, height: ph))

                // Draw classic 35mm sprocket perforations top & bottom
                let holeW = strip * 0.34
                let holeH = strip * 0.24
                let holePitch = holeW * 1.95
                let holeCount = max(4, Int((size.width - side * 2) / holePitch))
                let startX = (size.width - CGFloat(holeCount) * holePitch + (holePitch - holeW)) / 2
                rc.cgContext.setFillColor(UIColor(white: 0.17, alpha: 1).cgColor)
                for i in 0..<holeCount {
                    let hx = startX + CGFloat(i) * holePitch
                    let rTop = UIBezierPath(roundedRect: CGRect(x: hx, y: strip * 0.18, width: holeW, height: holeH), cornerRadius: holeH * 0.22)
                    let rBot = UIBezierPath(roundedRect: CGRect(x: hx, y: strip + ph + strip * 0.58, width: holeW, height: holeH), cornerRadius: holeH * 0.22)
                    rTop.fill(); rBot.fill()
                }
                // Kodak-gold film edge markings
                drawText("▲ 36A   XPAN LEICA 400", at: CGPoint(x: side, y: strip * 0.56), size: strip * 0.17, weight: .bold, color: kodakGold, kern: 1.5, mono: true)
                drawRightText("37   \(filterName.uppercased())", rightX: size.width - side, y: strip * 0.56, size: strip * 0.17, weight: .bold, color: kodakGold, kern: 1.2, mono: true)
                drawText(dev.uppercased(), at: CGPoint(x: side, y: strip + ph + strip * 0.16), size: strip * 0.17, weight: .bold, color: kodakGold, kern: 1.2, mono: true)
                drawRightText("\(spec)  ·  \(date)", rightX: size.width - side, y: strip + ph + strip * 0.16, size: strip * 0.15, weight: .semibold, color: kodakGold.withAlphaComponent(0.90), mono: true)
            }

        // 19. Textured Paper Mat (leica.apk film/13)
        case .filmTexturedPaper:
            let m = max(24, (baseDim * 0.055).rounded())
            let bottom = max(72, (baseDim * 0.12).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + m + bottom)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                // Warm archival rose-grey paper tint
                UIColor(red: 0.914, green: 0.898, blue: 0.875, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                // Fine gallery inner bezel
                let frameRect = CGRect(x: m, y: m, width: pw, height: ph)
                UIColor(white: 0.78, alpha: 1).setStroke()
                let border = UIBezierPath(rect: frameRect.insetBy(dx: -1.5, dy: -1.5))
                border.lineWidth = max(1.5, baseDim * 0.0018)
                border.stroke()
                photo.draw(in: frameRect)
                let by = m + ph
                drawCenteredText("\(dev.uppercased())   ·   \(filterName.uppercased())", centerX: size.width / 2, y: by + bottom * 0.28, size: bottom * 0.17, weight: .semibold, color: UIColor(white: 0.18, alpha: 1), kern: bottom * 0.03)
                drawCenteredText("\(spec)   |   \(date)", centerX: size.width / 2, y: by + bottom * 0.58, size: bottom * 0.125, weight: .regular, color: UIColor(white: 0.44, alpha: 1), kern: bottom * 0.02)
            }

        // 20. Frosted Blur Gold (leica.apk film/15, #CE9238)
        case .filmFrostedGold:
            let m = max(16, (baseDim * 0.036).rounded())
            let bottom = max(74, (baseDim * 0.115).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + m + bottom)
            let bronzeGold = UIColor(red: 0.808, green: 0.573, blue: 0.220, alpha: 1) // #CE9238
            let bg = makeAmbientBlurBackground(from: photo, size: size, dark: true)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                if let b = bg { b.draw(in: CGRect(origin: .zero, size: size)) }
                UIColor.black.withAlphaComponent(0.55).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: m, y: m, width: pw, height: ph))
                let by = m + ph
                drawCenteredText("◆  \(dev.uppercased())  ◆", centerX: size.width / 2, y: by + bottom * 0.25, size: bottom * 0.18, weight: .bold, color: bronzeGold, kern: bottom * 0.04)
                drawCenteredText("\(spec)   ·   \(date)", centerX: size.width / 2, y: by + bottom * 0.58, size: bottom * 0.125, weight: .medium, color: bronzeGold.withAlphaComponent(0.82), kern: bottom * 0.02)
            }

        // 21 & 22. Polaroid White & Polaroid Black (leica.apk Polaroid)
        case .polaroidWhite, .polaroidBlack:
            let isDark = (style == .polaroidBlack)
            let m = max(20, (baseDim * 0.048).rounded())
            let chin = max(96, (baseDim * 0.195).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + m + chin)
            let bgCol = isDark ? UIColor(red: 0.078, green: 0.078, blue: 0.086, alpha: 1) : UIColor(red: 0.985, green: 0.980, blue: 0.968, alpha: 1)
            let fgMain = isDark ? UIColor(white: 0.92, alpha: 1) : UIColor(white: 0.14, alpha: 1)
            let fgSub = isDark ? UIColor(white: 0.54, alpha: 1) : UIColor(white: 0.46, alpha: 1)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                bgCol.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: m, y: m, width: pw, height: ph))
                // Subtle inner border line around instant print window
                rc.cgContext.setStrokeColor((isDark ? UIColor.white : UIColor.black).withAlphaComponent(0.10).cgColor)
                rc.cgContext.setLineWidth(max(1, baseDim * 0.0014))
                rc.cgContext.stroke(CGRect(x: m, y: m, width: pw, height: ph))

                let by = m + ph
                drawCenteredText("\(filterName)  ·  \(dev)", centerX: size.width / 2, y: by + chin * 0.30, size: chin * 0.145, weight: .semibold, color: fgMain, kern: 0.8)
                drawCenteredText("\(spec)   ·   \(date)", centerX: size.width / 2, y: by + chin * 0.58, size: chin * 0.095, weight: .regular, color: fgSub, mono: true)
            }

        // 23. Minimalist Date & EXIF Stamp (leica.apk standard/8 + tag/9)
        case .minimalStamp:
            let size = CGSize(width: pw, height: ph)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                photo.draw(in: CGRect(origin: .zero, size: size))
                let pad = max(18, baseDim * 0.028)
                let fsz = max(15, baseDim * 0.021)
                drawText(dev.uppercased(), at: CGPoint(x: pad, y: ph - pad - fsz * 2.3), size: fsz, weight: .bold, color: .white, kern: 1.2, shadow: true)
                drawText(spec, at: CGPoint(x: pad, y: ph - pad - fsz * 1.1), size: fsz * 0.78, weight: .medium, color: UIColor.white.withAlphaComponent(0.88), shadow: true)
                drawRightText(date, rightX: pw - pad, y: ph - pad - fsz * 1.15, size: fsz * 0.86, weight: .semibold, color: UIColor(red: 1.0, green: 0.72, blue: 0.28, alpha: 0.95), mono: true, shadow: true)
            }
        }
    }

    // MARK: - Shared Compositors

    private func renderLeicaBottomBar(
        photo: UIImage,
        dev: String,
        sub: String,
        spec: String,
        date: String,
        dark: Bool,
        frosted: Bool,
        gold: Bool,
        limited: Bool
    ) -> UIImage {
        let pw = photo.size.width
        let ph = photo.size.height
        let baseDim = max(pw, ph)
        let strip = max(58, (baseDim * 0.090).rounded())
        let size = CGSize(width: pw, height: ph + strip)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1

        let bgImg = frosted ? makeAmbientBlurBackground(from: photo, size: size, dark: dark) : nil
        let fgPrimary: UIColor = gold
            ? UIColor(red: 0.902, green: 0.647, blue: 0.310, alpha: 1) // #E6A54F
            : (dark ? UIColor(white: 0.95, alpha: 1) : UIColor(white: 0.08, alpha: 1))
        let fgSecondary: UIColor = gold
            ? UIColor(red: 0.78, green: 0.56, blue: 0.28, alpha: 0.88)
            : (dark ? UIColor(white: 0.66, alpha: 1) : UIColor(white: 0.46, alpha: 1))
        let divCol = gold
            ? UIColor(red: 0.902, green: 0.647, blue: 0.310, alpha: 0.45)
            : (dark ? UIColor(white: 0.35, alpha: 1) : UIColor(white: 0.82, alpha: 1))

        return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
            if let b = bgImg {
                b.draw(in: CGRect(origin: .zero, size: size))
                (dark ? UIColor.black.withAlphaComponent(0.55) : UIColor.white.withAlphaComponent(0.72)).setFill()
                rc.fill(CGRect(x: 0, y: ph, width: pw, height: strip))
            } else {
                (dark ? UIColor(red: 0.055, green: 0.055, blue: 0.062, alpha: 1) : UIColor.white).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
            }
            photo.draw(in: CGRect(x: 0, y: 0, width: pw, height: ph))
            if limited {
                rc.cgContext.setFillColor((gold ? UIColor(red: 0.902, green: 0.647, blue: 0.310, alpha: 1) : UIColor(red: 0.886, green: 0.106, blue: 0.137, alpha: 1)).cgColor)
                rc.cgContext.fill(CGRect(x: 0, y: ph, width: pw, height: max(2, strip * 0.032)))
            }

            let pad = pw * 0.032
            drawText(dev, at: CGPoint(x: pad, y: ph + strip * 0.22), size: strip * 0.24, weight: .bold, color: fgPrimary)
            drawText(sub, at: CGPoint(x: pad, y: ph + strip * 0.56), size: strip * 0.135, weight: .regular, color: fgSecondary, kern: strip * 0.018)

            let specAttr: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: strip * 0.175, weight: .bold), .foregroundColor: fgPrimary]
            let dateAttr: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: strip * 0.13, weight: .regular), .foregroundColor: fgSecondary]
            let specSz = (spec as NSString).size(withAttributes: specAttr)
            let dateSz = (date as NSString).size(withAttributes: dateAttr)
            (spec as NSString).draw(at: CGPoint(x: pw - pad - specSz.width, y: ph + strip * 0.25), withAttributes: specAttr)
            (date as NSString).draw(at: CGPoint(x: pw - pad - dateSz.width, y: ph + strip * 0.57), withAttributes: dateAttr)

            let rightW = max(specSz.width, dateSz.width)
            let divX = pw - pad - rightW - strip * 0.22
            rc.cgContext.setStrokeColor(divCol.cgColor)
            rc.cgContext.setLineWidth(max(1.5, strip * 0.016))
            rc.cgContext.move(to: CGPoint(x: divX, y: ph + strip * 0.24))
            rc.cgContext.addLine(to: CGPoint(x: divX, y: ph + strip * 0.76))
            rc.cgContext.strokePath()

            let dotR = strip * 0.27
            drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: divX - strip * 0.22 - dotR, y: ph + strip * 0.50), radius: dotR)
        }
    }

    private func makeAmbientBlurBackground(from photo: UIImage, size: CGSize, dark: Bool) -> UIImage? {
        guard let ci = CIImage(image: photo) else { return nil }
        let thumbW: CGFloat = 120
        let sx = thumbW / max(1, ci.extent.width)
        let sy = (thumbW * (size.height / max(1, size.width))) / max(1, ci.extent.height)
        var small = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        let sat = CIFilter.colorControls()
        sat.inputImage = small
        sat.saturation = 1.45
        sat.brightness = dark ? -0.18 : 0.05
        small = sat.outputImage ?? small
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = small.clampedToExtent()
        blur.radius = 22
        let outRect = CGRect(origin: .zero, size: CGSize(width: thumbW, height: thumbW * (size.height / max(1, size.width))))
        guard let blurred = blur.outputImage?.cropped(to: outRect),
              let cg = ciContext.createCGImage(blurred, from: outRect) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Drawing Primitives

    private func drawLeicaBadge(in ctx: CGContext, center: CGPoint, radius: CGFloat) {
        if let img = BundledMedia.image("leica_badge.png") {
            img.draw(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            return
        }
        ctx.setFillColor(UIColor(red: 0.886, green: 0.106, blue: 0.137, alpha: 1).cgColor)
        ctx.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        let font = UIFont.italicSystemFont(ofSize: radius * 0.72)
        let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
        let sz = ("Leica" as NSString).size(withAttributes: attr)
        ("Leica" as NSString).draw(at: CGPoint(x: center.x - sz.width / 2, y: center.y - sz.height / 2), withAttributes: attr)
    }

    private func drawHasselbladWordmark(centeredAt pt: CGPoint, height: CGFloat, color: UIColor) {
        let baseDesc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body)
        let serif = baseDesc.withDesign(.serif)?.withSymbolicTraits([.traitBold, .traitItalic]) ?? baseDesc
        let font = UIFont(descriptor: serif, size: height)
        let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: height * 0.25]
        let sz = ("HASSELBLAD" as NSString).size(withAttributes: attr)
        ("HASSELBLAD" as NSString).draw(at: CGPoint(x: pt.x - sz.width / 2, y: pt.y - sz.height / 2), withAttributes: attr)
    }

    private func drawHasselbladWordmark(rightAlignedAt pt: CGPoint, height: CGFloat, color: UIColor) {
        let baseDesc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body)
        let serif = baseDesc.withDesign(.serif)?.withSymbolicTraits([.traitBold, .traitItalic]) ?? baseDesc
        let font = UIFont(descriptor: serif, size: height)
        let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: height * 0.20]
        let sz = ("HASSELBLAD" as NSString).size(withAttributes: attr)
        ("HASSELBLAD" as NSString).draw(at: CGPoint(x: pt.x - sz.width, y: pt.y - sz.height / 2), withAttributes: attr)
    }

    private func makeAttrs(size: CGFloat, weight: UIFont.Weight, color: UIColor, kern: CGFloat, mono: Bool, shadow: Bool) -> [NSAttributedString.Key: Any] {
        let font = mono ? UIFont.monospacedSystemFont(ofSize: size, weight: weight) : UIFont.systemFont(ofSize: size, weight: weight)
        var d: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if kern != 0 { d[.kern] = kern }
        if shadow {
            let s = NSShadow()
            s.shadowColor = UIColor.black.withAlphaComponent(0.65)
            s.shadowBlurRadius = size * 0.28
            s.shadowOffset = CGSize(width: 0, height: max(1, size * 0.06))
            d[.shadow] = s
        }
        return d
    }

    private func drawText(_ text: String, at pt: CGPoint, size: CGFloat, weight: UIFont.Weight, color: UIColor, kern: CGFloat = 0, mono: Bool = false, shadow: Bool = false) {
        (text as NSString).draw(at: pt, withAttributes: makeAttrs(size: size, weight: weight, color: color, kern: kern, mono: mono, shadow: shadow))
    }

    private func drawRightText(_ text: String, rightX: CGFloat, y: CGFloat, size: CGFloat, weight: UIFont.Weight, color: UIColor, kern: CGFloat = 0, mono: Bool = false, shadow: Bool = false) {
        let a = makeAttrs(size: size, weight: weight, color: color, kern: kern, mono: mono, shadow: shadow)
        let sz = (text as NSString).size(withAttributes: a)
        (text as NSString).draw(at: CGPoint(x: rightX - sz.width, y: y), withAttributes: a)
    }

    private func drawCenteredText(_ text: String, centerX: CGFloat, y: CGFloat, size: CGFloat, weight: UIFont.Weight, color: UIColor, kern: CGFloat = 0, mono: Bool = false, shadow: Bool = false) {
        let a = makeAttrs(size: size, weight: weight, color: color, kern: kern, mono: mono, shadow: shadow)
        let sz = (text as NSString).size(withAttributes: a)
        (text as NSString).draw(at: CGPoint(x: centerX - sz.width / 2, y: y), withAttributes: a)
    }
}

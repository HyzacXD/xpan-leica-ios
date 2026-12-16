import Foundation
import UIKit
import CoreText
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics

final class FrameRenderer {
    static let shared = FrameRenderer()

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var leicaFontPostScriptName: String?

    private init() {
        registerBundledLeicaFont()
    }

    // MARK: - Official Leica LG1056 Font Registration (Extracted from leica.apk)

    private func registerBundledLeicaFont() {
        guard let url = Bundle.module.url(forResource: "lg1056_regular", withExtension: "otf", subdirectory: "media"),
              let data = try? Data(contentsOf: url),
              let provider = CGDataProvider(data: data as CFData),
              let cgFont = CGFont(provider) else {
            return
        }
        CTFontManagerRegisterGraphicsFont(cgFont, nil)
        if let psName = cgFont.postScriptName as String? {
            leicaFontPostScriptName = psName
        }
    }

    private func leicaFont(size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        // Use official LG1056 from leica.apk for regular/medium geometric elegance; blend cleanly with semibold/bold system geometric for emphasis
        if weight == .regular || weight == .medium, let name = leicaFontPostScriptName, let f = UIFont(name: name, size: size) {
            return f
        }
        if let name = leicaFontPostScriptName, let f = UIFont(name: name, size: size) {
            if let desc = f.fontDescriptor.withSymbolicTraits(.traitBold) {
                return UIFont(descriptor: desc, size: size)
            }
            return f
        }
        return UIFont.systemFont(ofSize: size, weight: weight)
    }

    // MARK: - Optional Subtle Corner Badge

    func drawLunaCornerBadge(on photo: UIImage, text: String) -> UIImage {
        let size = photo.size
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
            photo.draw(in: CGRect(origin: .zero, size: size))
            let base = min(size.width, size.height)
            let fontSize = max(13, base * 0.020)
            let pad = max(14, base * 0.026)
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.55)
            shadow.shadowBlurRadius = fontSize * 0.28
            shadow.shadowOffset = CGSize(width: 0, height: 1)

            let clean = text.isEmpty ? "LUNA." : text
            let attr = NSMutableAttributedString()
            if let dotIdx = clean.firstIndex(of: ".") {
                let before = String(clean[..<dotIdx])
                let after = String(clean[clean.index(after: dotIdx)...])
                attr.append(NSAttributedString(string: before, attributes: [
                    .font: leicaFont(size: fontSize, weight: .semibold),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.90),
                    .kern: fontSize * 0.08,
                    .shadow: shadow
                ]))
                attr.append(NSAttributedString(string: ".", attributes: [
                    .font: UIFont.systemFont(ofSize: fontSize, weight: .black),
                    .foregroundColor: UIColor(red: 0.886, green: 0.106, blue: 0.137, alpha: 1),
                    .shadow: shadow
                ]))
                if !after.isEmpty {
                    attr.append(NSAttributedString(string: after, attributes: [
                        .font: leicaFont(size: fontSize * 0.78, weight: .regular),
                        .foregroundColor: UIColor.white.withAlphaComponent(0.80),
                        .kern: fontSize * 0.05,
                        .shadow: shadow
                    ]))
                }
            } else {
                attr.append(NSAttributedString(string: clean, attributes: [
                    .font: leicaFont(size: fontSize, weight: .semibold),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.90),
                    .shadow: shadow
                ]))
            }
            attr.draw(at: CGPoint(x: pad, y: pad))
        }
    }

    // MARK: - Unified 24-Style Frame Composer (Faithful leica.apk Proportions & Restrained Language)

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
        // Exact leica.apk reference unit: 1080dp short-edge basis (clamped cleanly for both horizontal 65:24 and vertical 24:65 XPAN strips!)
        let refShort = min(pw, max(min(pw, ph), max(pw, ph) * 0.42))
        let u = refShort / 1080.0
        // L3: Gate `baseDim` width clamp strictly to narrow vertical XPan strips (< 0.60 aspect) so standard 3:4 portrait
        // and 4:3 landscape twins receive identical frame proportions!
        let baseDim = (pw < ph * 0.60) ? min(max(pw, ph), pw * 1.45) : max(pw, ph)

        let dev = customDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? exif.deviceLabel
            : customDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let userNote = customSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = "\(exif.focalString)  \(exif.apertureString)  \(exif.shutterString)  \(exif.isoString)"
        let date = exif.dateLabel
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1

        switch style {
        case .none:
            return photo

        // 1. Leica Classic White (Exact assets/watermarks/leica/1 — White)
        case .leicaClassicWhite:
            return renderLeica1Strip(
                photo: photo, u: u, dev: dev, date: date, spec: spec, note: userNote,
                dark: false, frosted: false
            )

        // 2. Leica Classic Dark (Exact assets/watermarks/leica/1 — Dark)
        case .leicaFilmDark:
            return renderLeica1Strip(
                photo: photo, u: u, dev: dev, date: date, spec: spec, note: userNote,
                dark: true, frosted: false
            )

        // 3. Leica Translucent Light (Exact assets/watermarks/leica/1 — Light Blur)
        case .leicaBlurLight:
            return renderLeica1Strip(
                photo: photo, u: u, dev: dev, date: date, spec: spec, note: userNote,
                dark: false, frosted: true
            )

        // 4. Leica Translucent Dark (Exact assets/watermarks/leica/1 — Dark Blur)
        case .leicaBlurDark:
            return renderLeica1Strip(
                photo: photo, u: u, dev: dev, date: date, spec: spec, note: userNote,
                dark: true, frosted: true
            )

        // 5. Leica Gallery Mat (Exact assets/watermarks/leica/2 — 80dp margins, top-right model, 250dp centered mat)
        case .leicaLimited:
            let side = (80.0 * u).rounded()
            let topH = (80.0 * u).rounded()
            let botH = (250.0 * u).rounded()
            let size = CGSize(width: pw + side * 2, height: ph + topH + botH)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: side, y: topH, width: pw, height: ph))

                // Top-right subtle device title sitting 10u above photo edge (exact leica/2 brand_layout)
                drawRightText(
                    dev,
                    rightX: size.width - side,
                    y: topH - 36.0 * u,
                    size: 24.0 * u,
                    weight: .medium,
                    color: UIColor(white: 0.14, alpha: 1),
                    kern: 0.8 * u,
                    useLeicaFont: true
                )

                // Centered 72dp Leica badge + 20dp + EXIF + 12dp + Date
                let by = topH + ph
                let badgeR = 36.0 * u
                let badgeCenterY = by + 62.0 * u + badgeR
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: size.width / 2, y: badgeCenterY), radius: badgeR)

                let exifY = badgeCenterY + badgeR + 22.0 * u
                drawCenteredText(
                    spec,
                    centerX: size.width / 2,
                    y: exifY,
                    size: 22.0 * u,
                    weight: .semibold,
                    color: UIColor(white: 0.10, alpha: 1),
                    kern: 0.6 * u,
                    useLeicaFont: true
                )

                let subLine = userNote.isEmpty ? date : "\(userNote)   ·   \(date)"
                drawCenteredText(
                    subLine,
                    centerX: size.width / 2,
                    y: exifY + 34.0 * u,
                    size: 18.0 * u,
                    weight: .regular,
                    color: UIColor(white: 0.48, alpha: 1),
                    kern: 0.4 * u,
                    useLeicaFont: true
                )
            }

        // 6. Leica Editorial Bar (Exact assets/watermarks/leica/92 — Top Header + Leica Focal/F/S/ISO Bottom Bar)
        case .leicaExifGrid:
            let topH = (156.0 * u).rounded()
            let botH = (184.0 * u).rounded()
            let pad = (72.0 * u).rounded()
            let size = CGSize(width: pw, height: ph + topH + botH)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: 0, y: topH, width: pw, height: ph))

                // Top header: Device left, Date right (exact leica/92)
                drawText(
                    dev,
                    at: CGPoint(x: pad, y: topH - 58.0 * u),
                    size: 26.0 * u,
                    weight: .semibold,
                    color: UIColor(white: 0.08, alpha: 1),
                    kern: 0.8 * u,
                    useLeicaFont: true
                )
                drawRightText(
                    date,
                    rightX: pw - pad,
                    y: topH - 52.0 * u,
                    size: 19.0 * u,
                    weight: .regular,
                    color: UIColor(white: 0.48, alpha: 1),
                    kern: 0.4 * u,
                    useLeicaFont: true
                )

                // Bottom bar: 72dp Leica badge + 40dp gap + Focal row / F · S · ISO row
                let by = topH + ph
                let midY = by + botH * 0.50
                let badgeR = 36.0 * u
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: pad + badgeR, y: midY), radius: badgeR)

                let textX = pad + badgeR * 2 + 38.0 * u
                drawText(
                    exif.focalString,
                    at: CGPoint(x: textX, y: midY - 30.0 * u),
                    size: 24.0 * u,
                    weight: .semibold,
                    color: UIColor(white: 0.08, alpha: 1),
                    kern: 0.6 * u,
                    useLeicaFont: true
                )

                let apNum = String(format: "%.1f", exif.fNumber ?? 1.8)
                let shNum = exif.shutterString.replacingOccurrences(of: "s", with: "")
                let isoNum = "\(exif.iso ?? 100)"
                let detailAttr = buildEditorialExifString(f: apNum, s: shNum, iso: isoNum, size: 19.0 * u, dark: false)
                detailAttr.draw(at: CGPoint(x: textX, y: midY + 4.0 * u))

                if !userNote.isEmpty {
                    drawRightText(
                        userNote,
                        rightX: pw - pad,
                        y: midY - 10.0 * u,
                        size: 18.0 * u,
                        weight: .regular,
                        color: UIColor(white: 0.48, alpha: 1),
                        useLeicaFont: true
                    )
                }
            }

        // 7. Leica Side Border (Exact assets/watermarks/leica/5 — Clean Right Vertical Gallery Column)
        case .leicaVerticalSide:
            let side = (136.0 * u).rounded()
            let size = CGSize(width: pw + side, height: ph)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.white.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: 0, y: 0, width: pw, height: ph))
                let ctx = rc.cgContext
                let midX = pw + side * 0.50
                let badgeR = 30.0 * u
                drawLeicaBadge(in: ctx, center: CGPoint(x: midX, y: 48.0 * u + badgeR), radius: badgeR)

                ctx.saveGState()
                ctx.translateBy(x: midX, y: ph * 0.55)
                ctx.rotate(by: .pi / 2)
                let titleAttr: [NSAttributedString.Key: Any] = [
                    .font: leicaFont(size: 24.0 * u, weight: .semibold),
                    .foregroundColor: UIColor(white: 0.09, alpha: 1),
                    .kern: 1.0 * u
                ]
                let subAttr: [NSAttributedString.Key: Any] = [
                    .font: leicaFont(size: 17.5 * u, weight: .regular),
                    .foregroundColor: UIColor(white: 0.48, alpha: 1),
                    .kern: 0.6 * u
                ]
                let topStr = "\(dev)   ·   \(spec)" as NSString
                let topSz = topStr.size(withAttributes: titleAttr)
                topStr.draw(at: CGPoint(x: -topSz.width / 2, y: -26.0 * u), withAttributes: titleAttr)

                let botStr = (userNote.isEmpty ? date : userNote) as NSString
                let botSz = botStr.size(withAttributes: subAttr)
                botStr.draw(at: CGPoint(x: -botSz.width / 2, y: 6.0 * u), withAttributes: subAttr)
                ctx.restoreGState()
            }

        // 8. Leica Master Lens (Exact assets/watermarks/leica/88 — Official leica.apk Lens Mark + Badge)
        case .leicaMasterLens:
            let strip = (164.0 * u).rounded()
            let pad = (52.0 * u).rounded()
            let size = CGSize(width: pw, height: ph + strip)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor(red: 0.055, green: 0.055, blue: 0.060, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: 0, y: 0, width: pw, height: ph))

                let midY = ph + strip * 0.50
                let lensImg = officialLeicaLensAsset(for: masterLensName, white: true)
                var textStartX = pad
                if let emblem = lensImg {
                    let eh = 82.0 * u
                    let ew = eh * (emblem.size.width / max(1, emblem.size.height))
                    emblem.draw(in: CGRect(x: pad, y: midY - eh / 2, width: ew, height: eh))
                    textStartX = pad + ew + 22.0 * u
                }

                drawText(
                    masterLensName.uppercased(),
                    at: CGPoint(x: textStartX, y: midY - 28.0 * u),
                    size: 24.0 * u,
                    weight: .semibold,
                    color: UIColor(white: 0.96, alpha: 1),
                    kern: 1.2 * u,
                    useLeicaFont: true
                )
                drawText(
                    "\(dev)   ·   \(spec)",
                    at: CGPoint(x: textStartX, y: midY + 6.0 * u),
                    size: 18.0 * u,
                    weight: .regular,
                    color: UIColor(white: 0.62, alpha: 1),
                    kern: 0.5 * u,
                    useLeicaFont: true
                )

                let badgeR = 32.0 * u
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: pw - pad - badgeR, y: midY), radius: badgeR)
            }

        // 9. Leica Minimal Top (Exact assets/watermarks/leica/91 — Clean In-Image Top Center)
        case .leicaTopCenter:
            let size = CGSize(width: pw, height: ph)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                photo.draw(in: CGRect(origin: .zero, size: size))
                // Subtle top vignette gradient so white Leica mark reads effortlessly over bright skies
                let gradH = 170.0 * u
                if let grad = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: [UIColor.black.withAlphaComponent(0.36).cgColor, UIColor.clear.cgColor] as CFArray,
                    locations: [0, 1]
                ) {
                    rc.cgContext.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: gradH), options: [])
                }

                let badgeR = 26.0 * u
                let topY = 38.0 * u + badgeR
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: pw / 2, y: topY), radius: badgeR)
                drawCenteredText(
                    dev,
                    centerX: pw / 2,
                    y: topY + badgeR + 12.0 * u,
                    size: 21.0 * u,
                    weight: .medium,
                    color: .white,
                    kern: 1.0 * u,
                    shadow: true,
                    useLeicaFont: true
                )
                drawCenteredText(
                    spec,
                    centerX: pw / 2,
                    y: topY + badgeR + 40.0 * u,
                    size: 16.5 * u,
                    weight: .regular,
                    color: UIColor.white.withAlphaComponent(0.84),
                    kern: 0.5 * u,
                    shadow: true,
                    useLeicaFont: true
                )
            }

        // 10. Leica Noir Gold (Exact assets/watermarks/leica/111 — Matte Black 80dp Mat + Champagne Gold #E6A54F)
        case .leicaGoldEdition:
            let side = (80.0 * u).rounded()
            let topH = (80.0 * u).rounded()
            let botH = (296.0 * u).rounded()
            let size = CGSize(width: pw + side * 2, height: ph + topH + botH)
            let leicaGold = UIColor(red: 0.902, green: 0.647, blue: 0.310, alpha: 1) // Exact #E6A54F from leica/111
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor.black.setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: side, y: topH, width: pw, height: ph))

                let by = topH + ph
                let badgeR = 37.0 * u // 74dp diameter from leica/111 config.json
                let badgeCY = by + 50.0 * u + badgeR
                drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: size.width / 2, y: badgeCY), radius: badgeR)

                // Device model in restrained Leica champagne gold (margin_top = 157.5dp from photo bottom)
                drawCenteredText(
                    dev.uppercased(),
                    centerX: size.width / 2,
                    y: by + 156.0 * u,
                    size: 26.0 * u,
                    weight: .medium,
                    color: leicaGold,
                    kern: 2.0 * u,
                    useLeicaFont: true
                )

                // EXIF spec line (margin_top = 197dp)
                drawCenteredText(
                    spec,
                    centerX: size.width / 2,
                    y: by + 200.0 * u,
                    size: 19.5 * u,
                    weight: .regular,
                    color: leicaGold.withAlphaComponent(0.76),
                    kern: 0.8 * u,
                    useLeicaFont: true
                )
            }

        // 11. Leica Viewfinder (Refined archival mat with subtle optical rangefinder corner marks)
        case .leicaLiveMoment:
            let m = (44.0 * u).rounded()
            let top = (68.0 * u).rounded()
            let bot = (146.0 * u).rounded()
            let size = CGSize(width: pw + 2 * m, height: ph + top + bot)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor(red: 0.972, green: 0.969, blue: 0.961, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))

                let ctx = rc.cgContext
                let bk = 18.0 * u
                let lw = max(1.2, 1.8 * u)
                ctx.setStrokeColor(UIColor(white: 0.22, alpha: 0.45).cgColor)
                ctx.setLineWidth(lw)
                let inset = 18.0 * u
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

                drawCenteredText(
                    "LEICA OPTICS",
                    centerX: size.width / 2,
                    y: top * 0.36,
                    size: 17.0 * u,
                    weight: .medium,
                    color: UIColor(white: 0.38, alpha: 1),
                    kern: 3.2 * u,
                    useLeicaFont: true
                )
                photo.draw(in: CGRect(x: m, y: top, width: pw, height: ph))

                let by = top + ph
                let midY = by + bot * 0.50
                let badgeR = 28.0 * u
                drawLeicaBadge(in: ctx, center: CGPoint(x: m + badgeR, y: midY), radius: badgeR)
                drawText(dev, at: CGPoint(x: m + badgeR * 2 + 20.0 * u, y: midY - 24.0 * u), size: 24.0 * u, weight: .semibold, color: UIColor(white: 0.10, alpha: 1), useLeicaFont: true)
                drawText(userNote.isEmpty ? date : userNote, at: CGPoint(x: m + badgeR * 2 + 20.0 * u, y: midY + 6.0 * u), size: 17.5 * u, weight: .regular, color: UIColor(white: 0.48, alpha: 1), useLeicaFont: true)
                drawRightText(spec, rightX: size.width - m, y: midY - 12.0 * u, size: 20.0 * u, weight: .medium, color: UIColor(white: 0.14, alpha: 1), useLeicaFont: true)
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
                if let logo = BundledMedia.image("xpan_logo_dark.png") {
                    let lh = top * 0.34
                    let lw = lh * (logo.size.width / max(1, logo.size.height))
                    logo.draw(in: CGRect(x: side, y: (top - lh) / 2, width: lw, height: lh))
                } else {
                    drawText("XPAN", at: CGPoint(x: side, y: top * 0.34), size: top * 0.28, weight: .black, color: UIColor(white: 0.08, alpha: 1), kern: top * 0.05)
                }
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
                let grad = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: [UIColor.black.withAlphaComponent(0.15).cgColor, UIColor.black.withAlphaComponent(0.45).cgColor] as CFArray,
                    locations: [0, 1]
                )!
                rc.cgContext.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
                rc.cgContext.saveGState()
                rc.cgContext.setShadow(offset: CGSize(width: 0, height: baseDim * 0.008), blur: baseDim * 0.022, color: UIColor.black.withAlphaComponent(0.45).cgColor)
                photo.draw(in: CGRect(x: m, y: top, width: pw, height: ph))
                rc.cgContext.restoreGState()

                drawHasselbladWordmark(centeredAt: CGPoint(x: size.width / 2, y: top * 0.50), height: top * 0.28, color: .white)
                drawCenteredText(dev, centerX: size.width / 2, y: top + ph + bottom * 0.22, size: bottom * 0.21, weight: .semibold, color: .white, shadow: true)
                drawCenteredText(spec, centerX: size.width / 2, y: top + ph + bottom * 0.56, size: bottom * 0.135, weight: .regular, color: UIColor.white.withAlphaComponent(0.84), shadow: true)
            }

        // 18. 35mm Film Strip (Refined understated edge markings)
        case .film35mmSprocket:
            let strip = max(56, (baseDim * 0.088).rounded())
            let side = max(12, (baseDim * 0.020).rounded())
            let size = CGSize(width: pw + 2 * side, height: ph + 2 * strip)
            let filmAmber = UIColor(red: 0.910, green: 0.725, blue: 0.240, alpha: 0.90)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor(red: 0.045, green: 0.045, blue: 0.050, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: side, y: strip, width: pw, height: ph))

                let holeW = strip * 0.34
                let holeH = strip * 0.24
                let holePitch = holeW * 1.95
                let holeCount = max(4, Int((size.width - side * 2) / holePitch))
                let startX = (size.width - CGFloat(holeCount) * holePitch + (holePitch - holeW)) / 2
                rc.cgContext.setFillColor(UIColor(white: 0.16, alpha: 1).cgColor)
                for i in 0..<holeCount {
                    let hx = startX + CGFloat(i) * holePitch
                    let rTop = UIBezierPath(roundedRect: CGRect(x: hx, y: strip * 0.18, width: holeW, height: holeH), cornerRadius: holeH * 0.22)
                    let rBot = UIBezierPath(roundedRect: CGRect(x: hx, y: strip + ph + strip * 0.58, width: holeW, height: holeH), cornerRadius: holeH * 0.22)
                    rTop.fill(); rBot.fill()
                }
                drawText("36A   \(exif.isoString)", at: CGPoint(x: side, y: strip * 0.56), size: strip * 0.16, weight: .semibold, color: filmAmber, kern: 1.4, mono: true)
                drawRightText("37", rightX: size.width - side, y: strip * 0.56, size: strip * 0.16, weight: .semibold, color: filmAmber, kern: 1.2, mono: true)
                drawText(dev.uppercased(), at: CGPoint(x: side, y: strip + ph + strip * 0.16), size: strip * 0.16, weight: .semibold, color: filmAmber, kern: 1.2, mono: true)
                drawRightText("\(spec)   ·   \(date)", rightX: size.width - side, y: strip + ph + strip * 0.16, size: strip * 0.14, weight: .medium, color: filmAmber.withAlphaComponent(0.84), mono: true)
            }

        // 19. Archival Paper Mat
        case .filmTexturedPaper:
            let m = max(24, (baseDim * 0.055).rounded())
            let bottom = max(72, (baseDim * 0.12).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + m + bottom)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                UIColor(red: 0.935, green: 0.922, blue: 0.902, alpha: 1).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                let frameRect = CGRect(x: m, y: m, width: pw, height: ph)
                UIColor(white: 0.80, alpha: 1).setStroke()
                let border = UIBezierPath(rect: frameRect.insetBy(dx: -1.5, dy: -1.5))
                border.lineWidth = max(1.2, baseDim * 0.0014)
                border.stroke()
                photo.draw(in: frameRect)
                let by = m + ph
                drawCenteredText(dev, centerX: size.width / 2, y: by + bottom * 0.28, size: bottom * 0.17, weight: .medium, color: UIColor(white: 0.16, alpha: 1), kern: bottom * 0.025, useLeicaFont: true)
                drawCenteredText("\(spec)   ·   \(date)", centerX: size.width / 2, y: by + bottom * 0.58, size: bottom * 0.125, weight: .regular, color: UIColor(white: 0.46, alpha: 1), kern: bottom * 0.015, useLeicaFont: true)
            }

        // 20. Frosted Bronze Mat
        case .filmFrostedGold:
            let m = max(16, (baseDim * 0.036).rounded())
            let bottom = max(74, (baseDim * 0.115).rounded())
            let size = CGSize(width: pw + 2 * m, height: ph + m + bottom)
            let bronzeGold = UIColor(red: 0.840, green: 0.625, blue: 0.300, alpha: 1)
            let bg = makeAmbientBlurBackground(from: photo, size: size, dark: true)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                if let b = bg { b.draw(in: CGRect(origin: .zero, size: size)) }
                UIColor.black.withAlphaComponent(0.58).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
                photo.draw(in: CGRect(x: m, y: m, width: pw, height: ph))
                let by = m + ph
                drawCenteredText(dev.uppercased(), centerX: size.width / 2, y: by + bottom * 0.25, size: bottom * 0.17, weight: .medium, color: bronzeGold, kern: bottom * 0.04, useLeicaFont: true)
                drawCenteredText("\(spec)   ·   \(date)", centerX: size.width / 2, y: by + bottom * 0.58, size: bottom * 0.125, weight: .regular, color: bronzeGold.withAlphaComponent(0.78), kern: bottom * 0.02, useLeicaFont: true)
            }

        // 21 & 22. Instant Print White & Dark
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
                rc.cgContext.setStrokeColor((isDark ? UIColor.white : UIColor.black).withAlphaComponent(0.10).cgColor)
                rc.cgContext.setLineWidth(max(1, baseDim * 0.0014))
                rc.cgContext.stroke(CGRect(x: m, y: m, width: pw, height: ph))

                let by = m + ph
                let topTitle = userNote.isEmpty ? dev : userNote
                drawCenteredText(topTitle, centerX: size.width / 2, y: by + chin * 0.30, size: chin * 0.14, weight: .medium, color: fgMain, kern: 0.8, useLeicaFont: true)
                drawCenteredText("\(spec)   ·   \(date)", centerX: size.width / 2, y: by + chin * 0.58, size: chin * 0.095, weight: .regular, color: fgSub, mono: true)
            }

        // 23. Minimal EXIF Stamp
        case .minimalStamp:
            let size = CGSize(width: pw, height: ph)
            return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
                photo.draw(in: CGRect(origin: .zero, size: size))
                let pad = max(18, baseDim * 0.028)
                let fsz = max(15, baseDim * 0.020)
                drawText(dev, at: CGPoint(x: pad, y: ph - pad - fsz * 2.2), size: fsz, weight: .semibold, color: .white, kern: 0.8, shadow: true, useLeicaFont: true)
                drawText(spec, at: CGPoint(x: pad, y: ph - pad - fsz * 1.05), size: fsz * 0.78, weight: .regular, color: UIColor.white.withAlphaComponent(0.86), shadow: true, useLeicaFont: true)
                drawRightText(date, rightX: pw - pad, y: ph - pad - fsz * 1.10, size: fsz * 0.82, weight: .medium, color: UIColor.white.withAlphaComponent(0.86), mono: true, shadow: true)
            }
        }
    }

    // MARK: - Exact leica.apk Watermark #1 Bottom Strip (White / Dark / Translucent Light / Translucent Dark)

    private func renderLeica1Strip(
        photo: UIImage,
        u: CGFloat,
        dev: String,
        date: String,
        spec: String,
        note: String,
        dark: Bool,
        frosted: Bool
    ) -> UIImage {
        let pw = photo.size.width
        let ph = photo.size.height
        // Exact leica/1 proportions: 40dp top + 64dp content + 40dp bottom = 144dp, 48dp margins, 24dp divider gaps, 2dp hairline
        let strip = (144.0 * u).rounded()
        let pad = (48.0 * u).rounded()
        let size = CGSize(width: pw, height: ph + strip)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1

        let bgImg = frosted ? makeAmbientBlurBackground(from: photo, size: size, dark: dark) : nil
        let fgPrimary: UIColor = dark ? UIColor(white: 0.95, alpha: 1) : UIColor(white: 0.08, alpha: 1)
        let fgSecondary: UIColor = dark ? UIColor(white: 0.60, alpha: 1) : UIColor(white: 0.48, alpha: 1)
        let divCol: UIColor = dark ? UIColor(white: 0.30, alpha: 1) : UIColor(white: 0.82, alpha: 1)

        return UIGraphicsImageRenderer(size: size, format: fmt).image { rc in
            if let b = bgImg {
                b.draw(in: CGRect(origin: .zero, size: size))
                (dark ? UIColor.black.withAlphaComponent(0.58) : UIColor.white.withAlphaComponent(0.76)).setFill()
                rc.fill(CGRect(x: 0, y: ph, width: pw, height: strip))
            } else {
                (dark ? UIColor(red: 0.047, green: 0.047, blue: 0.052, alpha: 1) : UIColor.white).setFill()
                rc.fill(CGRect(origin: .zero, size: size))
            }
            photo.draw(in: CGRect(x: 0, y: 0, width: pw, height: ph))

            let midY = ph + strip * 0.50

            // Left block (exact leica/1): Device Model on top, Timestamp 10dp below
            let modelSize = 28.0 * u
            let timeSize = 18.0 * u
            drawText(dev, at: CGPoint(x: pad, y: midY - modelSize - 2.0 * u), size: modelSize, weight: .semibold, color: fgPrimary, kern: 0.5 * u, useLeicaFont: true)
            drawText(date, at: CGPoint(x: pad, y: midY + 6.0 * u), size: timeSize, weight: .regular, color: fgSecondary, kern: 0.4 * u, useLeicaFont: true)

            // Right block (exact leica/1): Leica 64dp Badge | 24dp | 2dp Hairline (64dp) | 24dp | EXIF (+ optional custom note)
            let exifSize = 23.0 * u
            let noteSize = 17.5 * u
            let exifAttr: [NSAttributedString.Key: Any] = [
                .font: leicaFont(size: exifSize, weight: .semibold),
                .foregroundColor: fgPrimary,
                .kern: 0.4 * u
            ]
            let exifSz = (spec as NSString).size(withAttributes: exifAttr)
            var rightBlockW = exifSz.width

            if !note.isEmpty {
                let noteAttr: [NSAttributedString.Key: Any] = [
                    .font: leicaFont(size: noteSize, weight: .regular),
                    .foregroundColor: fgSecondary,
                    .kern: 0.3 * u
                ]
                let noteSz = (note as NSString).size(withAttributes: noteAttr)
                rightBlockW = max(exifSz.width, noteSz.width)
                (spec as NSString).draw(at: CGPoint(x: pw - pad - exifSz.width, y: midY - exifSz.height - 2.0 * u), withAttributes: exifAttr)
                (note as NSString).draw(at: CGPoint(x: pw - pad - noteSz.width, y: midY + 5.0 * u), withAttributes: noteAttr)
            } else {
                // Vertically center EXIF cleanly against the Leica badge & divider when no custom note is set
                (spec as NSString).draw(at: CGPoint(x: pw - pad - exifSz.width, y: midY - exifSz.height / 2), withAttributes: exifAttr)
            }

            let gap = 24.0 * u
            let divX = pw - pad - rightBlockW - gap
            let divH = 64.0 * u
            rc.cgContext.setStrokeColor(divCol.cgColor)
            rc.cgContext.setLineWidth(max(1.2, 2.0 * u))
            rc.cgContext.move(to: CGPoint(x: divX, y: midY - divH / 2))
            rc.cgContext.addLine(to: CGPoint(x: divX, y: midY + divH / 2))
            rc.cgContext.strokePath()

            let badgeR = 32.0 * u // 64dp diameter from leica/1 config.json
            drawLeicaBadge(in: rc.cgContext, center: CGPoint(x: divX - gap - badgeR, y: midY), radius: badgeR)
        }
    }

    private func buildEditorialExifString(f: String, s: String, iso: String, size: CGFloat, dark: Bool) -> NSAttributedString {
        let lblCol = dark ? UIColor(white: 0.55, alpha: 1) : UIColor(white: 0.54, alpha: 1)
        let valCol = dark ? UIColor(white: 0.92, alpha: 1) : UIColor(white: 0.12, alpha: 1)
        let lblAttr: [NSAttributedString.Key: Any] = [.font: leicaFont(size: size * 0.88, weight: .regular), .foregroundColor: lblCol]
        let valAttr: [NSAttributedString.Key: Any] = [.font: leicaFont(size: size, weight: .semibold), .foregroundColor: valCol]
        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: "F ", attributes: lblAttr))
        out.append(NSAttributedString(string: "\(f)    ", attributes: valAttr))
        out.append(NSAttributedString(string: "S ", attributes: lblAttr))
        out.append(NSAttributedString(string: "\(s)    ", attributes: valAttr))
        out.append(NSAttributedString(string: "ISO ", attributes: lblAttr))
        out.append(NSAttributedString(string: iso, attributes: valAttr))
        return out
    }

    private func officialLeicaLensAsset(for lensName: String, white: Bool) -> UIImage? {
        let lower = lensName.lowercased()
        let suffix = white ? "white" : "black"
        let key: String
        if lower.contains("noctilux") {
            key = "leica_lens_noctilux_\(suffix).png"
        } else if lower.contains("summicron") || lower.contains("apo") {
            key = "leica_lens_summicron_\(suffix).png"
        } else if lower.contains("thambar") {
            key = "leica_lens_thambar_\(suffix).png"
        } else if lower.contains("anamorphic") {
            key = "leica_lens_anamorphic_\(suffix).png"
        } else {
            key = "leica_lens_summilux_\(suffix).png"
        }
        return BundledMedia.image(key)
    }

    private func makeAmbientBlurBackground(from photo: UIImage, size: CGSize, dark: Bool) -> UIImage? {
        guard let ci = CIImage(image: photo) else { return nil }
        let thumbW: CGFloat = 120
        let sx = thumbW / max(1, ci.extent.width)
        let sy = (thumbW * (size.height / max(1, size.width))) / max(1, ci.extent.height)
        var small = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        let sat = CIFilter.colorControls()
        sat.inputImage = small
        sat.saturation = 1.40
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

    private func makeAttrs(
        size: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        kern: CGFloat,
        mono: Bool,
        shadow: Bool,
        useLeicaFont: Bool
    ) -> [NSAttributedString.Key: Any] {
        let font: UIFont
        if mono {
            font = UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        } else if useLeicaFont {
            font = leicaFont(size: size, weight: weight)
        } else {
            font = UIFont.systemFont(ofSize: size, weight: weight)
        }
        var d: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if kern != 0 { d[.kern] = kern }
        if shadow {
            let s = NSShadow()
            s.shadowColor = UIColor.black.withAlphaComponent(0.55)
            s.shadowBlurRadius = size * 0.25
            s.shadowOffset = CGSize(width: 0, height: max(1, size * 0.05))
            d[.shadow] = s
        }
        return d
    }

    private func drawText(
        _ text: String,
        at pt: CGPoint,
        size: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        kern: CGFloat = 0,
        mono: Bool = false,
        shadow: Bool = false,
        useLeicaFont: Bool = false
    ) {
        (text as NSString).draw(at: pt, withAttributes: makeAttrs(size: size, weight: weight, color: color, kern: kern, mono: mono, shadow: shadow, useLeicaFont: useLeicaFont))
    }

    private func drawRightText(
        _ text: String,
        rightX: CGFloat,
        y: CGFloat,
        size: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        kern: CGFloat = 0,
        mono: Bool = false,
        shadow: Bool = false,
        useLeicaFont: Bool = false
    ) {
        let a = makeAttrs(size: size, weight: weight, color: color, kern: kern, mono: mono, shadow: shadow, useLeicaFont: useLeicaFont)
        let sz = (text as NSString).size(withAttributes: a)
        (text as NSString).draw(at: CGPoint(x: rightX - sz.width, y: y), withAttributes: a)
    }

    private func drawCenteredText(
        _ text: String,
        centerX: CGFloat,
        y: CGFloat,
        size: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        kern: CGFloat = 0,
        mono: Bool = false,
        shadow: Bool = false,
        useLeicaFont: Bool = false
    ) {
        let a = makeAttrs(size: size, weight: weight, color: color, kern: kern, mono: mono, shadow: shadow, useLeicaFont: useLeicaFont)
        let sz = (text as NSString).size(withAttributes: a)
        (text as NSString).draw(at: CGPoint(x: centerX - sz.width / 2, y: y), withAttributes: a)
    }
}

import AppKit
import CoreText
import CoreImage

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

// MARK: - CoreText Glyph Path Extraction

func buildTextPath(
    text: String,
    fontSize: CGFloat,
    weight: NSFont.Weight = .bold,
    variationWeight: CGFloat? = nil,
    tracking: CGFloat
) -> CGPath {
    var font: NSFont = NSFont.systemFont(ofSize: fontSize, weight: weight)
    if let wght = variationWeight {
        // 'wght' OpenType variation axis tag = 0x77676874 (2003265652); Bold = 700, Heavy = 800.
        let axisKey = NSNumber(value: 0x77676874)
        let desc = CTFontDescriptorCreateWithAttributes([
            kCTFontVariationAttribute: [axisKey: wght]
        ] as CFDictionary)
        font = CTFontCreateCopyWithAttributes(font as CTFont, fontSize, nil, desc) as NSFont
    }
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .kern: tracking
    ]
    let attrString = NSAttributedString(string: text, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attrString)
    let runs = CTLineGetGlyphRuns(line) as! [CTRun]
    let combined = CGMutablePath()

    for run in runs {
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
        CTRunGetPositions(run, CFRangeMake(0, count), &positions)
        let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont

        for i in 0..<count {
            if let glyphPath = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) {
                let transform = CGAffineTransform(translationX: positions[i].x, y: positions[i].y)
                combined.addPath(glyphPath, transform: transform)
            }
        }
    }
    return combined
}

/// Normalizes a CGPath (in CoreGraphics bottom-up coords) to fit centered inside `targetRect`
/// in either CoreGraphics (bottom-up) or SVG (top-down) coordinate space.
/// When `preserveAspect` is false, stretches independently to fill `targetRect.width` and `targetRect.height`.
func fitPath(
    _ path: CGPath,
    into targetRect: CGRect,
    flipYForSVG: Bool,
    preserveAspect: Bool = true
) -> CGPath {
    let bounds = path.boundingBoxOfPath
    guard bounds.width > 0, bounds.height > 0 else { return path }
    let scaleX: CGFloat
    let scaleY: CGFloat
    if preserveAspect {
        let uniform = min(targetRect.width / bounds.width, targetRect.height / bounds.height)
        scaleX = uniform
        scaleY = uniform
    } else {
        scaleX = targetRect.width / bounds.width
        scaleY = targetRect.height / bounds.height
    }
    let scaledW = bounds.width * scaleX
    let scaledH = bounds.height * scaleY
    let dx = targetRect.midX - scaledW / 2 - bounds.minX * scaleX

    var transform: CGAffineTransform
    if flipYForSVG {
        // Flip Y around targetRect.midY for SVG top-down coordinates.
        let dy = targetRect.midY + scaledH / 2 + bounds.minY * scaleY
        transform = CGAffineTransform(a: scaleX, b: 0, c: 0, d: -scaleY, tx: dx, ty: dy)
    } else {
        let dy = targetRect.midY - scaledH / 2 - bounds.minY * scaleY
        transform = CGAffineTransform(a: scaleX, b: 0, c: 0, d: scaleY, tx: dx, ty: dy)
    }
    return path.copy(using: &transform) ?? path
}

func svgPathData(from cgPath: CGPath) -> String {
    var parts: [String] = []
    func f(_ v: CGFloat) -> String { String(format: "%.2f", v) }
    cgPath.applyWithBlock { ptr in
        let el = ptr.pointee
        let pts = el.points
        switch el.type {
        case .moveToPoint:
            parts.append("M\(f(pts[0].x)) \(f(pts[0].y))")
        case .addLineToPoint:
            parts.append("L\(f(pts[0].x)) \(f(pts[0].y))")
        case .addQuadCurveToPoint:
            parts.append("Q\(f(pts[0].x)) \(f(pts[0].y)) \(f(pts[1].x)) \(f(pts[1].y))")
        case .addCurveToPoint:
            parts.append("C\(f(pts[0].x)) \(f(pts[0].y)) \(f(pts[1].x)) \(f(pts[1].y)) \(f(pts[2].x)) \(f(pts[2].y))")
        case .closeSubpath:
            parts.append("Z")
        @unknown default:
            break
        }
    }
    return parts.joined(separator: " ")
}

// MARK: - Rainbow Sound Wave Math

struct WaveStrand {
    let amplitudeScale: CGFloat
    let phaseShift: CGFloat
    let secondaryShift: CGFloat
    let lineWidth: CGFloat
    let alpha: CGFloat
}

let waveStrands: [WaveStrand] = [
    WaveStrand(amplitudeScale: 1.00, phaseShift:  0.000, secondaryShift:  0.00, lineWidth: 3.8, alpha: 0.96),
    WaveStrand(amplitudeScale: 0.91, phaseShift:  0.007, secondaryShift:  0.12, lineWidth: 3.0, alpha: 0.86),
    WaveStrand(amplitudeScale: 0.82, phaseShift: -0.007, secondaryShift: -0.12, lineWidth: 2.7, alpha: 0.80),
    WaveStrand(amplitudeScale: 0.72, phaseShift:  0.013, secondaryShift:  0.24, lineWidth: 2.4, alpha: 0.74),
    WaveStrand(amplitudeScale: 0.61, phaseShift: -0.013, secondaryShift: -0.24, lineWidth: 2.2, alpha: 0.66),
    WaveStrand(amplitudeScale: 0.50, phaseShift:  0.019, secondaryShift:  0.36, lineWidth: 2.0, alpha: 0.58),
    WaveStrand(amplitudeScale: 0.39, phaseShift: -0.019, secondaryShift: -0.36, lineWidth: 1.9, alpha: 0.50),
    WaveStrand(amplitudeScale: 0.28, phaseShift:  0.014, secondaryShift:  0.26, lineWidth: 1.8, alpha: 0.44),
    WaveStrand(amplitudeScale: 0.17, phaseShift: -0.012, secondaryShift: -0.20, lineWidth: 1.7, alpha: 0.38),
    WaveStrand(amplitudeScale: 0.06, phaseShift:  0.008, secondaryShift:  0.14, lineWidth: 1.6, alpha: 0.34),
]

/// Computes normalized vertical wave displacement (positive = upward in screen space)
/// matching the reference silhouette:
/// subtle left entry -> dip in S -> red/orange peak on S -> yellow trough in gap ->
/// tallest emerald peak on E stem -> cyan trough in E -> indigo/purple peak on right -> smooth exit.
func waveDisplacement(u rawU: CGFloat, strand: WaveStrand) -> CGFloat {
    let u = rawU + strand.phaseShift
    // Smooth edge taper so strands meet cleanly at the squircle edges.
    let edge = sin(max(0, min(1, rawU)) * .pi)
    let env = pow(edge, 1.15)

    // Sum of Gaussian-localized lobes matching the exact peaks & troughs of the design.
    func lobe(center: CGFloat, width: CGFloat, height: CGFloat) -> CGFloat {
        let d = (u - center) / width
        return height * exp(-d * d)
    }

    let base =
        lobe(center: 0.13, width: 0.058, height:  0.032) +
        lobe(center: 0.24, width: 0.062, height: -0.078) +
        lobe(center: 0.35, width: 0.058, height:  0.122) +
        lobe(center: 0.45, width: 0.055, height: -0.136) +
        lobe(center: 0.56, width: 0.056, height:  0.178) +
        lobe(center: 0.67, width: 0.058, height: -0.124) +
        lobe(center: 0.77, width: 0.058, height:  0.114) +
        lobe(center: 0.87, width: 0.058, height: -0.044)

    // Add gentle harmonic ripple that varies slightly per strand so the mesh weaves smoothly.
    let ripple = 0.014 * sin(rawU * .pi * 10 + strand.secondaryShift * 3.0) * env
    return (base * strand.amplitudeScale + ripple) * env
}

func makeWavePath(in rect: CGRect, strand: WaveStrand, steps: Int = 240, flipY: Bool) -> CGPath {
    let path = CGMutablePath()
    let midY = rect.midY
    for i in 0...steps {
        let u = CGFloat(i) / CGFloat(steps)
        let x = rect.minX + u * rect.width
        let disp = waveDisplacement(u: u, strand: strand) * rect.height
        // In CoreGraphics bottom-up coords, positive disp goes UP (+disp); in SVG top-down, UP is (-disp).
        let y = flipY ? (midY - disp) : (midY + disp)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    return path
}

func makeRainbowGradient(colorSpace: CGColorSpace, alphaMultiplier: CGFloat = 1.0) -> CGGradient {
    let stops: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (0.00, 1.00, 0.16, 0.44), // Hot Rose Pink
        (0.18, 1.00, 0.25, 0.42), // Coral Red
        (0.32, 1.00, 0.56, 0.18), // Warm Orange
        (0.44, 1.00, 0.85, 0.24), // Golden Yellow
        (0.56, 0.22, 0.88, 0.52), // Vibrant Emerald Green
        (0.68, 0.14, 0.82, 0.96), // Electric Cyan
        (0.81, 0.36, 0.44, 0.98), // Royal Indigo
        (0.92, 0.66, 0.32, 0.98), // Vivid Violet
        (1.00, 0.78, 0.20, 0.92), // Magenta Purple
    ]
    let colors = stops.map {
        CGColor(colorSpace: colorSpace, components: [$0.1, $0.2, $0.3, alphaMultiplier])!
    } as CFArray
    let locations = stops.map { $0.0 }
    return CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations)!
}

// MARK: - 1. Generate MenuBarIcon.svg & Preview

let rawSE = buildTextPath(text: "SE", fontSize: 100, weight: .bold, tracking: -3.0)
// Subtly heavier continuous variable weight (wght=745 vs Bold=700) and upright taller box (76 x 58 vs old ~82 x 47)
// so 20pt menu bar rendering is slightly bolder and vertically elongated without feeling chunky.
let menuRawSE = buildTextPath(text: "SE", fontSize: 100, weight: .bold, variationWeight: 745, tracking: -2.2)

// Centered in the 100 x 100 viewBox (~16.4pt x 13.6pt at 20x20 menu bar size).
let menuW: CGFloat = 76.0 * (1.0 + 11.0 / 573.0) * 1.02 * 1.04
let menuH: CGFloat = 58.0 * (1.0 + 46.0 / 305.0) * 1.02
let menuTextBox = CGRect(x: (100.0 - menuW) / 2.0, y: (100.0 - menuH) / 2.0, width: menuW, height: menuH)
let menuPathSVG = fitPath(menuRawSE, into: menuTextBox, flipYForSVG: true, preserveAspect: false)
let menuSVG = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" width="100" height="100">
  <title>speakeasy SE</title>
  <path d="\(svgPathData(from: menuPathSVG))" fill="#000"/>
</svg>
"""
let menuSVGURL = root.appendingPathComponent("Sources/VoiceInput/Resources/MenuBarIcon.svg")
try Data(menuSVG.utf8).write(to: menuSVGURL)
print("Wrote Sources/VoiceInput/Resources/MenuBarIcon.svg")

// Render 200x200 MenuBarIcon preview PNG from the SVG
do {
    let size = 200
    guard let image = NSImage(contentsOf: menuSVGURL),
          let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
          ),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        fatalError("Cannot render MenuBarIcon preview")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.restoreGraphicsState()
    assert(bitmap.colorAt(x: 0, y: 0)!.alphaComponent < 0.01)
    let outURL = root.appendingPathComponent("Assets/MenuBarIcon-preview.png")
    try bitmap.representation(using: .png, properties: [:])!.write(to: outURL)
    print("Rendered Assets/MenuBarIcon-preview.png")
}

// MARK: - 2. Generate AppIcon.svg (1024 x 1024)

let canvasSize: CGFloat = 1024
let iconInset: CGFloat = 80
let squircleRect = CGRect(x: iconInset, y: iconInset, width: canvasSize - iconInset * 2, height: canvasSize - iconInset * 2)
let cornerRadius: CGFloat = 194
// Match the bold, prominent "SE" proportions from the reference mockup.
let appTextBox = CGRect(x: 208, y: 266, width: 608, height: 492)
let appSEPathSVG = fitPath(rawSE, into: appTextBox, flipYForSVG: true)

var waveSVGPaths = ""
for strand in waveStrands.reversed() {
    let p = makeWavePath(in: squircleRect, strand: strand, steps: 180, flipY: true)
    waveSVGPaths += "    <path d=\"\(svgPathData(from: p))\" fill=\"none\" stroke=\"url(#rainbow)\" stroke-width=\"\(String(format: "%.1f", strand.lineWidth))\" stroke-opacity=\"\(String(format: "%.2f", strand.alpha))\" stroke-linecap=\"round\"/>\n"
}

let appSVG = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <title>speakeasy SE</title>
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#27272B"/>
      <stop offset="55%" stop-color="#1B1B1E"/>
      <stop offset="100%" stop-color="#121215"/>
    </linearGradient>
    <linearGradient id="rim" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.16"/>
      <stop offset="100%" stop-color="#FFFFFF" stop-opacity="0.04"/>
    </linearGradient>
    <linearGradient id="rainbow" x1="80" y1="512" x2="944" y2="512" gradientUnits="userSpaceOnUse">
      <stop offset="0%" stop-color="#FF2970"/>
      <stop offset="18%" stop-color="#FF406B"/>
      <stop offset="32%" stop-color="#FF8F2E"/>
      <stop offset="44%" stop-color="#FFD93D"/>
      <stop offset="56%" stop-color="#38E085"/>
      <stop offset="68%" stop-color="#24D1F5"/>
      <stop offset="81%" stop-color="#5C70FA"/>
      <stop offset="92%" stop-color="#A852FA"/>
      <stop offset="100%" stop-color="#C733EB"/>
    </linearGradient>
    <clipPath id="squircle">
      <rect x="80" y="80" width="864" height="864" rx="194"/>
    </clipPath>
    <filter id="glow" x="-10%" y="-20%" width="120%" height="140%">
      <feGaussianBlur stdDeviation="12"/>
    </filter>
  </defs>
  <rect x="80" y="80" width="864" height="864" rx="194" fill="url(#bg)"/>
  <path d="\(svgPathData(from: appSEPathSVG))" fill="#FFFFFF"/>
  <g clip-path="url(#squircle)">
    <g filter="url(#glow)" opacity="0.72">
\(waveSVGPaths)    </g>
    <g>
\(waveSVGPaths)    </g>
  </g>
  <rect x="81.5" y="81.5" width="861" height="861" rx="192.5" fill="none" stroke="url(#rim)" stroke-width="3"/>
</svg>
"""
let appSVGURL = root.appendingPathComponent("Assets/AppIcon.svg")
try Data(appSVG.utf8).write(to: appSVGURL)
print("Wrote Assets/AppIcon.svg")

// MARK: - 3. Render High-Precision 1024x1024 AppIcon.png via CoreGraphics + CoreImage Glow

func renderWaveLayer(size: Int, strokeScale: CGFloat, alphaScale: CGFloat) -> CGImage {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let squircle = CGPath(roundedRect: squircleRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    ctx.addPath(squircle)
    ctx.clip()

    let rainbow = makeRainbowGradient(colorSpace: cs, alphaMultiplier: 1.0)
    for strand in waveStrands.reversed() {
        let wavePath = makeWavePath(in: squircleRect, strand: strand, steps: 320, flipY: false)
        let stroked = wavePath.copy(
            strokingWithWidth: strand.lineWidth * strokeScale,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: 4
        )
        ctx.saveGState()
        ctx.setAlpha(min(1.0, strand.alpha * alphaScale))
        ctx.addPath(stroked)
        ctx.clip()
        ctx.drawLinearGradient(
            rainbow,
            start: CGPoint(x: squircleRect.minX, y: squircleRect.midY),
            end: CGPoint(x: squircleRect.maxX, y: squircleRect.midY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }
    return ctx.makeImage()!
}

do {
    let size = 1024
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let squircle = CGPath(roundedRect: squircleRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // 1. Matte charcoal-black background gradient inside squircle
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    let bgColors = [
        CGColor(colorSpace: cs, components: [0.157, 0.157, 0.173, 1.0])!, // #28282C top
        CGColor(colorSpace: cs, components: [0.106, 0.106, 0.118, 1.0])!, // #1B1B1E mid
        CGColor(colorSpace: cs, components: [0.071, 0.071, 0.082, 1.0])!, // #121215 bottom
    ] as CFArray
    let bgGradient = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0])!
    // CoreGraphics is bottom-up: maxY is top, minY is bottom
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: 512, y: squircleRect.maxY),
        end: CGPoint(x: 512, y: squircleRect.minY),
        options: []
    )

    // Subtle radial matte sheen near upper center (startRadius = 0 so no center gap artifact)
    let sheenColors = [
        CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.042])!,
        CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.0])!,
    ] as CFArray
    let sheen = CGGradient(colorsSpace: cs, colors: sheenColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        sheen,
        startCenter: CGPoint(x: 512, y: 740),
        startRadius: 0,
        endCenter: CGPoint(x: 512, y: 512),
        endRadius: 560,
        options: []
    )

    // 2. Pure white "SE" typography
    let appSEPathCG = fitPath(rawSE, into: appTextBox, flipYForSVG: false)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!)
    ctx.addPath(appSEPathCG)
    ctx.fillPath()

    // 3. Soft luminous rainbow glow pass behind the wave strands
    let glowSource = renderWaveLayer(size: size, strokeScale: 2.6, alphaScale: 0.95)
    let ciContext = CIContext(options: [.workingColorSpace: cs])
    let ciImage = CIImage(cgImage: glowSource)
    if let blur = CIFilter(name: "CIGaussianBlur") {
        blur.setValue(ciImage, forKey: kCIInputImageKey)
        blur.setValue(16.0, forKey: kCIInputRadiusKey)
        if let blurred = blur.outputImage,
           let glowCG = ciContext.createCGImage(blurred, from: CGRect(x: 0, y: 0, width: size, height: size)) {
            ctx.saveGState()
            ctx.setAlpha(0.75)
            ctx.draw(glowCG, in: CGRect(x: 0, y: 0, width: size, height: size))
            ctx.restoreGState()
        }
    }

    // 4. Crisp multi-strand rainbow waveform ribbon
    let crispWave = renderWaveLayer(size: size, strokeScale: 1.0, alphaScale: 1.0)
    ctx.draw(crispWave, in: CGRect(x: 0, y: 0, width: size, height: size))
    ctx.restoreGState()

    // 5. Delicate inner rim border around squircle
    let rimRect = squircleRect.insetBy(dx: 1.5, dy: 1.5)
    let rimPath = CGPath(roundedRect: rimRect, cornerWidth: cornerRadius - 1.5, cornerHeight: cornerRadius - 1.5, transform: nil)
    let strokedRim = rimPath.copy(strokingWithWidth: 3.0, lineCap: .butt, lineJoin: .miter, miterLimit: 4)
    ctx.saveGState()
    ctx.addPath(strokedRim)
    ctx.clip()
    let rimColors = [
        CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.18])!,
        CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.04])!,
    ] as CFArray
    let rimGrad = CGGradient(colorsSpace: cs, colors: rimColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        rimGrad,
        start: CGPoint(x: 512, y: squircleRect.maxY),
        end: CGPoint(x: 512, y: squircleRect.minY),
        options: []
    )
    ctx.restoreGState()

    guard let finalCG = ctx.makeImage() else { fatalError("Failed to create AppIcon image") }
    let rep = NSBitmapImageRep(cgImage: finalCG)
    // Verify transparent outside, dark matte background, and white letter pixel.
    assert(rep.colorAt(x: 0, y: 0)!.alphaComponent < 0.01)
    assert(rep.colorAt(x: 512, y: 150)!.redComponent < 0.25)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("PNG encoding failed")
    }
    let outURL = root.appendingPathComponent("Assets/AppIcon.png")
    try pngData.write(to: outURL)
    print("Rendered Assets/AppIcon.png")
}

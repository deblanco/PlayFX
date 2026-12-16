import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import CoreVideo
import Foundation
import ImageIO
import StreamCore

// psrp showcase --clips DIR --out showcase.mov [--icon icon.png] [--fps 120] [--rife model.mlpackage]
// A comparison video of the picture modes on real footage (clips recorded with `/record`): each segment is a split
// screen, a slanted line between the stream as it arrives and a mode, each side drawn by its own StreamRenderer at
// 4K with the app's settings; frame generation pairs the game's 30 real frames a second with VideoToolbox's ×4
// (¼, ½, ¾ between each pair), the in-between images the app makes on a 120 Hz screen. The clips it reads:
// gta-1080-walk.mov, gta-1080-idle.mov, gta-720-spin.mov (all 60 fps streams) and gta-1080-spin.mov.
// --rife makes a second video instead: VideoToolbox ×4 against RIFE ×4 (a 1080p model from scripts/convert-rife.py, run
// on the GPU) on the same real frames.

private let outWidth = 3840, outHeight = 2160
private let ice = CGColor(srgbRed: 0xa9 / 255, green: 0xc8 / 255, blue: 1, alpha: 1)

/// What a side shows between the game's real frames: the stream as it comes (no frame generation), each real frame
/// held, or images made between them by VideoToolbox (the app's engine) or RIFE (`psrp rife`'s model).
private enum Motion { case stream, hold, videoToolbox, rife }

private struct Side {
    let label: String
    let params: RenderParams
    var motion = Motion.stream
}

private struct Segment {
    let title: String
    let detail: String
    let clip: String
    let skip: Double
    let seconds: Double
    let left: Side
    let right: Side
    /// The part of the 4K picture to show, enlarged (nil: all of it).
    let zoom: CGRect?
    /// The game's real frames, with images made after each one on a side.
    var frameGeneration: Bool { left.motion != .stream || right.motion != .stream }
}

private func params(_ upscaler: UpscaleMode, sharpness: Float = 0, deblock: Float = 0, deband: Float = 0, ml: Bool = false) -> RenderParams {
    var p = RenderParams()
    p.upscaler = upscaler
    p.sharpness = sharpness
    p.deblock = deblock
    p.deband = deband
    p.mlUpscale = ml
    return p
}

private let enhanced = params(.metalFX, sharpness: 0.3)

/// The modes video: every picture mode against the stream as it arrives.
private let modeSegments = [
    Segment(title: "Upscaling", detail: "1080p stream to 4K: MetalFX + sharpening 0.3", clip: "gta-1080-walk.mov", skip: 1, seconds: 8,
            left: Side(label: "Original", params: params(.bilinear)), right: Side(label: "PlayFX Enhanced", params: enhanced),
            zoom: CGRect(x: 0.18, y: 0.08, width: 0.62, height: 0.62)),
    Segment(title: "Clean-up", detail: "Deblock 0.5 + deband 0.5 on top: smoother night sky and shadows", clip: "gta-1080-idle.mov", skip: 1, seconds: 7,
            left: Side(label: "Enhanced", params: enhanced),
            right: Side(label: "+ Deblock + Deband", params: params(.metalFX, sharpness: 0.3, deblock: 0.5, deband: 0.5)),
            zoom: CGRect(x: 0.30, y: 0.02, width: 0.5, height: 0.5)),
    Segment(title: "ML super-resolution", detail: "720p stream to 4K: Apple ML super-resolution, then MetalFX", clip: "gta-720-spin.mov", skip: 2, seconds: 7,
            left: Side(label: "Original 720p", params: params(.bilinear)),
            right: Side(label: "ML + MetalFX", params: params(.metalFX, sharpness: 0.3, ml: true)),
            zoom: CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.6)),
    Segment(title: "Frame generation", detail: "30 real frames a second, ×4 with VideoToolbox frame interpolation (120 Hz screens)",
            clip: "gta-1080-spin.mov", skip: 2, seconds: 8,
            left: Side(label: "30 FPS", params: enhanced, motion: .hold),
            right: Side(label: "120 FPS ×4", params: enhanced, motion: .videoToolbox), zoom: nil),
]

/// The RIFE video: the app's engine against RIFE, both ×4 on the same real frames.
private let rifeSegments = [
    Segment(title: "Camera spin", detail: "Both ×4 from the same 30 real frames a second · VideoToolbox 15 ms an image, RIFE 64 ms (1080p, M2 Pro)",
            clip: "gta-1080-spin.mov", skip: 2, seconds: 8,
            left: Side(label: "VideoToolbox ×4", params: enhanced, motion: .videoToolbox),
            right: Side(label: "RIFE 4.25 ×4", params: enhanced, motion: .rife), zoom: nil),
    Segment(title: "Up close", detail: "The same spin, enlarged: where fast edges tear or smear in the made images",
            clip: "gta-1080-spin.mov", skip: 11, seconds: 7,
            left: Side(label: "VideoToolbox ×4", params: enhanced, motion: .videoToolbox),
            right: Side(label: "RIFE 4.25 ×4", params: enhanced, motion: .rife),
            zoom: CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.5)),
    Segment(title: "Walking", detail: "Slow motion, a moving character: the case both handle best",
            clip: "gta-1080-walk.mov", skip: 1, seconds: 7,
            left: Side(label: "VideoToolbox ×4", params: enhanced, motion: .videoToolbox),
            right: Side(label: "RIFE 4.25 ×4", params: enhanced, motion: .rife), zoom: nil),
]

func showcase(_ args: Args) throws {
    let usage = "usage: psrp showcase --clips DIR --out showcase.mov [--icon icon.png] [--fps 120] [--rife model.mlpackage]"
    guard let dir = args["clips"], let out = args["out"] else { throw fail(usage) }
    guard FrameInterpolator.isAvailable else { throw fail("frame interpolation isn't available on this Mac") }
    let fps = Int(args["fps"] ?? "") ?? 120
    let rifePath = args["rife"]
    let segments = rifePath == nil ? modeSegments : rifeSegments
    let icon = args["icon"].flatMap { CGImageSourceCreateWithURL(URL(fileURLWithPath: $0) as CFURL, nil) }
        .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }

    let video = try VideoOut(url: URL(fileURLWithPath: out), fps: fps)
    // The title card, over the first segment's opening picture, blurred.
    let opening = try BenchClip("\(dir)/\(segments[0].clip)", size: nil, pan: nil)
    for _ in 0..<Int(segments[0].skip * 60) { _ = opening.next() }
    let background = opening.next().flatMap { SideRenderer(enhanced).render($0) }.flatMap(blurred)
    try video.card(background: background, icon: icon, lines: rifePath == nil
        ? ["Every picture mode, on a real PS5 stream", "Recorded from a PS5 over Remote Play · drawn by PlayFX's own renderer"]
        : ["Frame generation: VideoToolbox against RIFE", "The same PS5 footage, ×4 to 120 fps · RIFE made offline: too slow to run live"])
    for segment in segments {
        log("[showcase] \(segment.title)…")
        let clip = try BenchClip("\(dir)/\(segment.clip)", size: nil, pan: nil)
        let left = SideRenderer(segment.left.params), right = SideRenderer(segment.right.params)
        let frames = Int(segment.seconds * Double(fps))
        let sourceRate = 60.0
        for _ in 0..<Int(segment.skip * sourceRate) { _ = clip.next() }
        var written = 0
        func put(_ l: CGImage, _ r: CGImage) throws {
            let t = Double(written) / Double(fps)
            try video.frame { ctx in
                compose(ctx, left: l, right: r, segment: segment, t: t, fadeIn: t, fadeOut: segment.seconds - t)
                if segment.frameGeneration {
                    ticks(ctx, t: t, line: lineX(t, segment.seconds), generatedLeft: segment.left.motion != .hold)
                }
            }
            written += 1
        }
        if segment.frameGeneration {
            // The game's real frames (repeats of a 30 fps game in a 60 fps stream dropped), each with three images
            // after it (¼, ½, ¾) on a side that makes them, or held on one that doesn't.
            let makers = (left: FrameInterpolator(), right: FrameInterpolator())
            let rife = try [segment.left.motion, segment.right.motion].contains(.rife)
                ? RIFEModel(path: rifePath ?? "", units: .cpuAndGPU, clip: clip) : nil
            func between(_ motion: Motion, _ maker: FrameInterpolator, _ previous: CVPixelBuffer, _ frame: CVPixelBuffer) throws -> [CVPixelBuffer] {
                switch motion {
                case .videoToolbox: maker.make(previous: previous, current: frame, phases: [0.25, 0.5, 0.75], steps: 2) ?? []
                case .rife: try rife?.make(previous: previous, current: frame, phases: [0.25, 0.5, 0.75]) ?? []
                case .stream, .hold: []
                }
            }
            var detector = RepeatDetector()
            var previous: CVPixelBuffer?
            while written < frames, let frame = clip.next() {
                if let previous, let difference = StreamSession.pictureDifference(previous, frame), detector.isRepeat(difference: difference) { continue }
                defer { previous = frame }
                guard let previous else { continue }
                let made = (left: try between(segment.left.motion, makers.left, previous, frame),
                            right: try between(segment.right.motion, makers.right, previous, frame))
                guard let realLeft = left.render(previous), let realRight = right.render(previous) else { throw fail("render failed") }
                try put(realLeft, realRight)
                for i in 0..<3 where written < frames {
                    let l = i < made.left.count ? left.render(made.left[i]) ?? realLeft : realLeft
                    let r = i < made.right.count ? right.render(made.right[i]) ?? realRight : realRight
                    try put(l, r)
                }
            }
        } else {
            let repeatsPerSource = max(1, Int((Double(fps) / sourceRate).rounded()))
            while written < frames, let frame = clip.next() {
                guard let l = left.render(frame), let r = right.render(frame) else { throw fail("render failed") }
                for _ in 0..<repeatsPerSource where written < frames { try put(l, r) }
            }
        }
        log("[showcase] \(segment.title): \(written) frames")
    }
    try video.card(background: nil, icon: icon, lines: rifePath == nil
        ? ["Remote Play for Mac", "Upscaling · clean-up · ML super-resolution · frame generation"]
        : ["PlayFX makes its images with VideoToolbox", "1080p: 15 ms an image on the Neural Engine · RIFE: 64 ms on the GPU MetalFX needs"])
    video.finish()
    log("[showcase] wrote \(out)")
}

/// One side's renderer: the app's StreamRenderer with fixed settings, drawing a stream frame at 4K.
private final class SideRenderer {
    let renderer: StreamRenderer
    init(_ params: RenderParams) {
        guard let made = StreamRenderer() else { fatalError("no Metal device") }
        renderer = made
        renderer.showsTestPattern = false
        renderer.params = params
        renderer.setUpscaleTarget(drawableSize: CGSize(width: outWidth, height: outHeight))
    }
    func render(_ frame: CVPixelBuffer) -> CGImage? {
        renderer.display(frame)
        renderer.waitForUpscaling()
        return renderer.snapshot(width: outWidth, height: outHeight)
    }
}

// MARK: Drawing (Core Graphics, origin bottom left)

/// Where the dividing line crosses the middle of the frame: it slides in, then sweeps slowly to and fro.
private func lineX(_ t: Double, _ length: Double) -> Double {
    let centre = Double(outWidth) / 2
    let enter = min(t / 0.8, 1)
    let eased = 1 - pow(1 - enter, 3)
    let start = Double(outWidth) * 1.05
    let sweep = Double(outWidth) * 0.14 * sin(2 * .pi * max(t - 0.8, 0) / 7)
    return start + (centre - start) * eased + sweep * eased
}

private let slant = Double(outHeight) * tan(10 * Double.pi / 180) / 2

private func compose(_ ctx: CGContext, left: CGImage, right: CGImage, segment: Segment, t: Double, fadeIn: Double, fadeOut: Double) {
    let full = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
    func draw(_ image: CGImage) {
        if let zoom = segment.zoom,
           let part = image.cropping(to: CGRect(x: zoom.minX * Double(image.width), y: zoom.minY * Double(image.height),
                                                width: zoom.width * Double(image.width), height: zoom.height * Double(image.height))) {
            ctx.interpolationQuality = .none // enlarged pixel for pixel, so what each side drew is what's seen
            ctx.draw(part, in: full)
        } else {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: full)
        }
    }
    let x = lineX(t, segment.seconds)
    let top = x + slant, bottom = x - slant
    draw(right)
    ctx.saveGState()
    ctx.beginPath()
    ctx.move(to: CGPoint(x: 0, y: 0))
    ctx.addLine(to: CGPoint(x: bottom, y: 0))
    ctx.addLine(to: CGPoint(x: top, y: Double(outHeight)))
    ctx.addLine(to: CGPoint(x: 0, y: Double(outHeight)))
    ctx.closePath()
    ctx.clip()
    draw(left)
    ctx.restoreGState()

    // The line: a soft ice glow with a white core.
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 40, color: ice)
    ctx.setStrokeColor(ice)
    ctx.setLineWidth(10)
    ctx.move(to: CGPoint(x: bottom, y: 0))
    ctx.addLine(to: CGPoint(x: top, y: Double(outHeight)))
    ctx.strokePath()
    ctx.restoreGState()
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
    ctx.setLineWidth(3)
    ctx.move(to: CGPoint(x: bottom, y: 0))
    ctx.addLine(to: CGPoint(x: top, y: Double(outHeight)))
    ctx.strokePath()

    // The two labels, either side of the line near the top.
    let labelY = Double(outHeight) - 190
    let lineAtLabel = bottom + (top - bottom) * (labelY + 50) / Double(outHeight)
    pill(ctx, segment.left.label, x: lineAtLabel - 70, y: labelY, alignRight: true, accent: false)
    pill(ctx, segment.right.label, x: lineAtLabel + 70, y: labelY, alignRight: false, accent: true)

    // The segment's caption, bottom left (above the frame strip in frame generation).
    caption(ctx, segment.title, segment.detail, y: segment.frameGeneration ? 290 : 120)
    if segment.zoom != nil {
        text(ctx, "Enlarged \(String(format: "%.1f", 1 / segment.zoom!.width))× from the 4K picture", size: 40, weight: .regular,
             color: CGColor(gray: 1, alpha: 0.7), x: Double(outWidth) - 120, y: segment.frameGeneration ? 290 : 120, alignRight: true)
    }

    // A fade through black at the segment's ends.
    let fade = max(0, 1 - min(fadeIn, fadeOut) / 0.3)
    if fade > 0 {
        ctx.setFillColor(CGColor(gray: 0, alpha: fade))
        ctx.fill(full)
    }
}

/// The frame strip of frame generation: real frames (white) on both sides, the generated ones (ice) on the right
/// (and on the left too when it makes them), scrolling at a constant speed.
private func ticks(_ ctx: CGContext, t: Double, line: Double, generatedLeft: Bool) {
    let pixelsPerSecond = 2400.0, y = 90.0, height = 90.0
    let realSpacing = pixelsPerSecond / 30, step = pixelsPerSecond / 120
    let shift = (t * pixelsPerSecond).truncatingRemainder(dividingBy: realSpacing)
    let lineAtStrip = line - slant + 2 * slant * (y + height / 2) / Double(outHeight)
    ctx.setFillColor(CGColor(gray: 0, alpha: 0.45))
    ctx.fill(CGRect(x: 0, y: y - 30, width: Double(outWidth), height: height + 60))
    var x = -shift - realSpacing
    var index = 0
    while x < Double(outWidth) + realSpacing {
        let real = index % 4 == 0
        let onLeft = x < lineAtStrip
        if real || !onLeft || generatedLeft {
            ctx.setFillColor(real ? CGColor(gray: 1, alpha: 0.95) : ice)
            ctx.fill(CGRect(x: x - 4, y: y + (real ? 0 : 12), width: 8, height: real ? height : height - 24))
        }
        x += step
        index += 1
    }
}

private enum Weight { case regular, semibold, bold }

private func font(_ size: Double, _ weight: Weight) -> CTFont {
    let base = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
    let value: Double = switch weight { case .regular: 0; case .semibold: 0.3; case .bold: 0.4 }
    let descriptor = CTFontDescriptorCreateWithAttributes([
        kCTFontFamilyNameAttribute: CTFontCopyFamilyName(base),
        kCTFontTraitsAttribute: [kCTFontWeightTrait: value],
    ] as CFDictionary)
    return CTFontCreateWithFontDescriptor(descriptor, size, nil)
}

/// Draws one line of text with its baseline at `y`; returns its width.
@discardableResult
private func text(_ ctx: CGContext, _ string: String, size: Double, weight: Weight, color: CGColor, x: Double, y: Double,
                  alignRight: Bool = false, centred: Bool = false) -> Double {
    let attributed = NSAttributedString(string: string, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font(size, weight),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ])
    let line = CTLineCreateWithAttributedString(attributed)
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    ctx.textPosition = CGPoint(x: alignRight ? x - width : centred ? x - width / 2 : x, y: y)
    CTLineDraw(line, ctx)
    return width
}

private func pill(_ ctx: CGContext, _ label: String, x: Double, y: Double, alignRight: Bool, accent: Bool) {
    let size = 84.0, padding = 44.0
    let attributed = NSAttributedString(string: label, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font(size, .bold)])
    let width = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil) + 2 * padding
    let rect = CGRect(x: alignRight ? x - width : x, y: y - 34, width: width, height: 136)
    let path = CGPath(roundedRect: rect, cornerWidth: 26, cornerHeight: 26, transform: nil)
    ctx.addPath(path)
    ctx.setFillColor(CGColor(gray: 0.02, alpha: 0.62))
    ctx.fillPath()
    ctx.addPath(path)
    ctx.setStrokeColor(accent ? ice : CGColor(gray: 1, alpha: 0.35))
    ctx.setLineWidth(5)
    ctx.strokePath()
    text(ctx, label, size: size, weight: .bold, color: accent ? ice : CGColor(gray: 1, alpha: 0.95), x: rect.minX + padding, y: y)
}

private func caption(_ ctx: CGContext, _ title: String, _ detail: String, y: Double) {
    let x = 120.0
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 24, color: CGColor(gray: 0, alpha: 0.9))
    text(ctx, title, size: 96, weight: .bold, color: CGColor(gray: 1, alpha: 1), x: x, y: y + 72)
    text(ctx, detail, size: 52, weight: .regular, color: CGColor(gray: 1, alpha: 0.85), x: x, y: y)
    ctx.restoreGState()
}

private func blurred(_ image: CGImage) -> CGImage? {
    let context = CIContext()
    let input = CIImage(cgImage: image)
    let blur = input.clampedToExtent().applyingGaussianBlur(sigma: 90).cropped(to: input.extent)
    let dimmed = blur.applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.45, kCIInputSaturationKey: 0.5])
    return context.createCGImage(dimmed, from: input.extent)
}

private func drawCard(_ ctx: CGContext, background: CGImage?, icon: CGImage?, title: String, lines: [String], t: Double, length: Double) {
    let full = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
    ctx.setFillColor(CGColor(gray: 0.03, alpha: 1))
    ctx.fill(full)
    if let background { ctx.draw(background, in: full) }
    let midX = Double(outWidth) / 2, midY = Double(outHeight) / 2
    if let icon {
        let side = 420.0
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 80, color: ice)
        ctx.draw(icon, in: CGRect(x: midX - side / 2, y: midY + 40, width: side, height: side))
        ctx.restoreGState()
    }
    text(ctx, title, size: 150, weight: .bold, color: CGColor(gray: 1, alpha: 1), x: midX, y: midY - 160, centred: true)
    for (i, line) in lines.enumerated() {
        text(ctx, line, size: 58, weight: .regular, color: i == 0 ? ice : CGColor(gray: 1, alpha: 0.75), x: midX,
             y: midY - 290 - Double(i) * 90, centred: true)
    }
    let fade = max(0, 1 - min(t, length - t) / 0.4)
    if fade > 0 {
        ctx.setFillColor(CGColor(gray: 0, alpha: fade))
        ctx.fill(full)
    }
}

// MARK: The file

/// Writes 4K HEVC frames drawn with Core Graphics into the writer's own buffers.
private final class VideoOut {
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let fps: Int
    private var count = 0

    init(url: URL, fps: Int) throws {
        try? FileManager.default.removeItem(at: url)
        self.fps = fps
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: outWidth, AVVideoHeightKey: outHeight,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 120_000_000, AVVideoExpectedSourceFrameRateKey: fps],
        ])
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outWidth, kCVPixelBufferHeightKey as String: outHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ])
        writer.add(input)
        guard writer.startWriting() else { throw fail("can't write \(url.path): \(writer.error?.localizedDescription ?? "?")") }
        writer.startSession(atSourceTime: .zero)
    }

    func frame(_ draw: (CGContext) -> Void) throws {
        var made: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess,
              let buffer = made else { throw fail("no output buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: outWidth, height: outHeight, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        if let ctx { draw(ctx) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
        guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(count), timescale: CMTimeScale(fps))) else {
            throw fail("couldn't append a frame: \(writer.error?.localizedDescription ?? "?")")
        }
        count += 1
    }

    /// Three seconds of a card: the PlayFX mark and title with `lines` under it.
    func card(background: CGImage?, icon: CGImage?, lines: [String]) throws {
        let length = 3.0
        for i in 0..<Int(length * Double(fps)) {
            let t = Double(i) / Double(fps)
            try frame { drawCard($0, background: background, icon: icon, title: "PlayFX", lines: lines, t: t, length: length) }
        }
    }

    func finish() {
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
    }
}

import AVFoundation
import CoreVideo
import Foundation
import Metal
import StreamCore
import VideoToolbox

// psrp predict <in.mov> [--frames N] [--size 1920x1080] [--pan DX,DY] [--flow-scale 0.5] [--quality normal|high]
// The Predict spike (an idea from PushFPS): instead of waiting for the next picture to make the images between two,
// show the newest one at once and forecast the next image from it, moving its pixels along the motion between the
// last two pictures. Every pixel of a forecast is a pixel of the newest picture, moved.
// Motion: VideoToolbox's optical flow (Neural Engine) from the previous picture to the newest, at --flow-scale of the
// frame. Moving: a Metal compute pass that samples the newest picture where each pixel's content was half a picture
// ago, along the flow's backward vectors.
// Quality is measured as `psrp interpolate --truth` does: every other frame is held back as the answer. Each held
// frame is forecast from the two shown frames before it, and scored (PSNR: mean, worst frame, worst 16x9 tile)
// next to holding the newest frame (what the screen shows without images in between) and VideoToolbox's midpoint
// between its two neighbours (which needs the next frame: the delay Predict saves). See docs/FRAME_INTERPOLATION.md.
// --size scales the clip's frames to a stream size first (a window recording isn't one). --pan makes a synthetic pan
// instead: a --size window moving DX,DY pixels a frame over the clip's first frame, turning back at its edges (a
// known motion, and a reversal where a forecast overshoots).

private let warpSource = """
#include <metal_stdlib>
using namespace metal;

// Each output pixel takes the newest picture's colour from where its content was `t` of an interval earlier:
// the backward flow at that pixel points to where it was in the previous picture, one interval back.
kernel void forecast(texture2d<float, access::sample> newest [[texture(0)]],
                     texture2d<float, access::sample> flow [[texture(1)]],
                     texture2d<float, access::write> out [[texture(2)]],
                     constant float &t [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    uint w = out.get_width(), h = out.get_height();
    if (gid.x >= w || gid.y >= h) return;
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    // Flow is in pixels of the flow field: into normalised units of the frame.
    float2 back = flow.sample(s, uv).rg / float2(flow.get_width(), flow.get_height());
    out.write(newest.sample(s, uv + t * back), gid);
}
"""

func predict(_ args: Args) throws {
    guard let input = args.positional.first else {
        throw fail("usage: psrp predict <in.mov> [--frames N] [--size 1920x1080] [--pan DX,DY] [--flow-scale 0.5] [--quality normal|high]")
    }
    guard #available(macOS 26.0, *) else { throw fail("needs macOS 26") }
    guard VTOpticalFlowConfiguration.isSupported else { throw fail("VideoToolbox's optical flow isn't supported here") }
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let library = try? device.makeLibrary(source: warpSource, options: nil),
          let kernel = library.makeFunction(name: "forecast"),
          let pipeline = try? device.makeComputePipelineState(function: kernel) else { throw fail("no Metal device or shader") }
    let limit = Int(args["frames"] ?? "") ?? .max
    let flowScale = Double(args["flow-scale"] ?? "") ?? 0.5

    let asset = AVURLAsset(url: URL(fileURLWithPath: input))
    let track = try blocking { try await asset.loadTracks(withMediaType: .video).first }
    guard let track else { throw fail("\(input) has no video") }
    let size = try blocking { try await track.load(.naturalSize) }
    let sourceWidth = Int(size.width), sourceHeight = Int(size.height)
    let wanted = (args["size"] ?? "").split(separator: "x").compactMap { Int($0) }
    let width = wanted.count == 2 ? wanted[0] : sourceWidth, height = wanted.count == 2 ? wanted[1] : sourceHeight
    let pan = (args["pan"] ?? "").split(separator: ",").compactMap { Int($0) }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ])
    reader.add(output)
    guard reader.startReading() else { throw fail("can't read \(input): \(reader.error?.localizedDescription ?? "?")") }

    var transferOut: VTPixelTransferSession?
    VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferOut)
    guard let transfer = transferOut else { throw fail("no pixel transfer session") }
    var cacheOut: CVMetalTextureCache?
    CVMetalTextureCacheCreate(nil, nil, device, nil, &cacheOut)
    guard let cache = cacheOut else { throw fail("no Metal texture cache") }

    func buffer(_ format: OSType, _ w: Int, _ h: Int, attributes: [String: Any] = [:]) -> CVPixelBuffer? {
        var attrs = attributes
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [:]
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, format, attrs as CFDictionary, &b)
        return b
    }
    func convert(_ frame: CVPixelBuffer, _ format: OSType, _ w: Int, _ h: Int) -> CVPixelBuffer? {
        guard let out = buffer(format, w, h), VTPixelTransferSessionTransferImage(transfer, from: frame, to: out) == noErr else { return nil }
        return out
    }
    func bgra(_ frame: CVPixelBuffer) -> CVPixelBuffer? { convert(frame, kCVPixelFormatType_32BGRA, width, height) }

    // The frames, as NV12 at the stream size: the clip's, scaled, or a window panning over its first frame.
    var panBase: CVPixelBuffer?
    var produced = 0
    func nextFrame() -> CVPixelBuffer? {
        defer { produced += 1 }
        if pan.count == 2 {
            if panBase == nil {
                guard let sample = output.copyNextSampleBuffer(), let first = CMSampleBufferGetImageBuffer(sample) else { return nil }
                panBase = convert(first, kCVPixelFormatType_32BGRA, sourceWidth, sourceHeight)
            }
            guard let base = panBase, let window = buffer(kCVPixelFormatType_32BGRA, width, height) else { return nil }
            // A triangle wave inside the room the frame leaves: constant speed, turning back at the edges.
            func place(_ step: Int, _ room: Int) -> Int {
                guard room > 0 else { return 0 }
                let p = abs(step * produced) % (2 * room)
                return p <= room ? p : 2 * room - p
            }
            let x = place(pan[0], sourceWidth - width), y = place(pan[1], sourceHeight - height)
            CVPixelBufferLockBaseAddress(base, .readOnly)
            CVPixelBufferLockBaseAddress(window, [])
            defer {
                CVPixelBufferUnlockBaseAddress(window, [])
                CVPixelBufferUnlockBaseAddress(base, .readOnly)
            }
            guard let from = CVPixelBufferGetBaseAddress(base), let to = CVPixelBufferGetBaseAddress(window) else { return nil }
            let fromRow = CVPixelBufferGetBytesPerRow(base), toRow = CVPixelBufferGetBytesPerRow(window)
            for row in 0..<height {
                memcpy(to + row * toRow, from + (y + row) * fromRow + x * 4, width * 4)
            }
            return convert(window, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width, height)
        }
        guard let sample = output.copyNextSampleBuffer(), let frame = CMSampleBufferGetImageBuffer(sample) else { return nil }
        if width == sourceWidth, height == sourceHeight { return frame }
        return convert(frame, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, width, height)
    }
    func texture(_ b: CVPixelBuffer, _ format: MTLPixelFormat) -> MTLTexture? {
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, b, nil, format, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), 0, &t)
        return t.flatMap(CVMetalTextureGetTexture)
    }

    // The flow field's size, and its session.
    let fieldWidth = Int((Double(width) * flowScale).rounded()) & ~1
    let fieldHeight = Int((Double(height) * flowScale).rounded()) & ~1
    let quality: VTOpticalFlowConfiguration.QualityPrioritization = args["quality"] == "high" ? .quality : .normal
    guard let config = VTOpticalFlowConfiguration(frameWidth: fieldWidth, frameHeight: fieldHeight,
                                                  qualityPrioritization: quality, revision: VTOpticalFlowConfiguration.defaultRevision)
    else { throw fail("optical flow refuses \(fieldWidth)x\(fieldHeight)") }
    let flow = VTFrameProcessor()
    try flow.startSession(configuration: config)
    defer { flow.endSession() }
    let fieldFormat = config.frameSupportedPixelFormats.first?.uint32Value ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    var poolOut: CVPixelBufferPool?
    CVPixelBufferPoolCreate(nil, nil, MetalFXInterpolatorBench.metal(config.destinationPixelBufferAttributes) as CFDictionary, &poolOut)
    guard let flowPool = poolOut else { throw fail("no flow buffer pool") }
    print("forecast: optical flow at \(fieldWidth)x\(fieldHeight) (\(quality == .quality ? "quality" : "normal")) + Metal warp, \(width)x\(height)"
          + (pan.count == 2 ? ", synthetic pan \(pan[0]),\(pan[1]) px a frame" : ""))

    let interpolator = FrameInterpolator()
    var flowTimes: [Double] = [], warpTimes: [Double] = [], totals: [Double] = []
    var scores: (forecast: [FrameQuality], hold: [FrameQuality], midpoint: [FrameQuality]) = ([], [], [])
    var shown: [(frame: CVPixelBuffer, small: CVPixelBuffer)] = [] // the last two shown frames, newest last
    var held: CVPixelBuffer?
    var pendingMidpoint: (previous: CVPixelBuffer, real: CVPixelBuffer)?
    var timestamp: Int64 = 0
    var index = 0
    while index < limit, let frame = nextFrame() {
        defer { index += 1 }
        if index % 2 == 1 { held = frame; continue }
        // The midpoint of the held frame before this one, now that its next neighbour is here.
        if let pending = pendingMidpoint, let real = bgra(pending.real),
           let made = interpolator.make(previous: pending.previous, current: frame, phases: [0.5], steps: 1)?.first,
           let image = bgra(made) {
            scores.midpoint.append(benchQuality(image, real))
        }
        pendingMidpoint = nil
        guard let small = convert(frame, fieldFormat, fieldWidth, fieldHeight) else { throw fail("can't scale a frame") }
        shown.append((frame, small))
        if shown.count > 2 { shown.removeFirst() }
        // The held frame that follows this one is answered later; forecast it now, from the two shown frames.
        guard shown.count == 2 else { continue }
        let (previous, newest) = (shown[0], shown[1])
        let started = DispatchTime.now().uptimeNanoseconds
        var forward: CVPixelBuffer?, backward: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, flowPool, &forward)
        CVPixelBufferPoolCreatePixelBuffer(nil, flowPool, &backward)
        timestamp += 1
        guard let forward, let backward,
              let source = VTFrameProcessorFrame(buffer: previous.small, presentationTimeStamp: CMTime(value: timestamp - 1, timescale: 30)),
              let next = VTFrameProcessorFrame(buffer: newest.small, presentationTimeStamp: CMTime(value: timestamp, timescale: 30)),
              let destination = VTFrameProcessorOpticalFlow(forwardFlow: forward, backwardFlow: backward),
              let parameters = VTOpticalFlowParameters(sourceFrame: source, nextFrame: next, submissionMode: .sequential,
                                                       destinationOpticalFlow: destination) else { throw fail("can't set up the flow") }
        // The completion-handler call, waited for: Swift's `process(parameters:)` is a lazy async sequence.
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var flowError: Error?
        flow.process(parameters: parameters) { _, error in
            flowError = error
            finished.signal()
        }
        finished.wait()
        if let flowError { throw fail("optical flow failed: \(flowError.localizedDescription)") }
        let flowDone = DispatchTime.now().uptimeNanoseconds
        guard let newestBGRA = bgra(newest.frame), let result = buffer(kCVPixelFormatType_32BGRA, width, height),
              let newestTexture = texture(newestBGRA, .bgra8Unorm), let flowTexture = texture(backward, .rg16Float),
              let outTexture = texture(result, .bgra8Unorm), let cb = queue.makeCommandBuffer(),
              let encoder = cb.makeComputeCommandEncoder() else { throw fail("can't set up the warp") }
        var t: Float = 0.5
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(newestTexture, index: 0)
        encoder.setTexture(flowTexture, index: 1)
        encoder.setTexture(outTexture, index: 2)
        encoder.setBytes(&t, length: MemoryLayout<Float>.size, index: 0)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        let done = DispatchTime.now().uptimeNanoseconds
        flowTimes.append(Double(flowDone - started) / 1e6)
        warpTimes.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
        totals.append(Double(done - started) / 1e6)
        // The answer is the held frame that comes right after `newest`: read it ahead.
        guard let answer = nextFrame() else { break }
        index += 1
        held = answer
        if let real = bgra(answer) {
            scores.forecast.append(benchQuality(result, real))
            scores.hold.append(benchQuality(newestBGRA, real))
        }
        pendingMidpoint = (newest.frame, answer)
    }
    _ = held

    func stats(_ v: [Double]) -> String {
        guard !v.isEmpty else { return "—" }
        let s = v.sorted()
        func pct(_ p: Double) -> Double { s[min(s.count - 1, Int(Double(s.count - 1) * p))] }
        return String(format: "mean %.1f ms · p50 %.1f · p95 %.1f · max %.1f", s.reduce(0, +) / Double(s.count), pct(0.5), pct(0.95), s.last ?? 0)
    }
    func line(_ name: String, _ v: [FrameQuality]) -> String {
        String(format: "  %@ %6.2f · %6.2f · %6.2f  (%d)", name.padding(toLength: 22, withPad: " ", startingAt: 0),
               v.map(\.psnr).reduce(0, +) / Double(max(v.count, 1)), v.map(\.psnr).min() ?? 0, v.map(\.worstTile).min() ?? 0, v.count)
    }
    print("frames: \(index) (\(width)x\(height)); forecasts: \(totals.count)")
    print("optical flow, wall:   \(stats(flowTimes))")
    print("warp, GPU:            \(stats(warpTimes))")
    print("forecast, wall total: \(stats(totals))")
    print("PSNR against the real frame, dB: mean · worst frame · worst tile (16x9)  (count)")
    print(line("forecast (Predict)", scores.forecast))
    print(line("hold newest", scores.hold))
    print(line("VT midpoint (waits)", scores.midpoint))
}

/// How close two BGRA images of the same size are (`FrameQuality`).
private func benchQuality(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> FrameQuality {
    CVPixelBufferLockBaseAddress(a, .readOnly)
    CVPixelBufferLockBaseAddress(b, .readOnly)
    defer {
        CVPixelBufferUnlockBaseAddress(a, .readOnly)
        CVPixelBufferUnlockBaseAddress(b, .readOnly)
    }
    guard let pa = CVPixelBufferGetBaseAddress(a)?.assumingMemoryBound(to: UInt8.self),
          let pb = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self) else {
        return FrameQuality(psnr: 0, worstTile: 0)
    }
    return FrameQuality(pa, rowBytes: CVPixelBufferGetBytesPerRow(a), pb, rowBytes: CVPixelBufferGetBytesPerRow(b),
                        width: CVPixelBufferGetWidth(a), height: CVPixelBufferGetHeight(a))
}

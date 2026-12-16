import AVFoundation
import CoreVideo
import Foundation
import StreamCore
import VideoToolbox

/// A clip's frames for the offline benches (`psrp predict`, `psrp rife`): NV12 IOSurfaces at a stream size. Either the
/// clip's own frames, scaled to `size` (a window recording isn't a stream size), or with `pan` a synthetic pan: a
/// `size` window moving DX,DY pixels a frame over the clip's first frame, turning back at its edges (a known motion,
/// and a reversal).
final class BenchClip {
    let width: Int, height: Int
    let sourceWidth: Int, sourceHeight: Int
    let pan: [Int]
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let transfer: VTPixelTransferSession
    private var panBase: CVPixelBuffer?
    private var produced = 0

    /// `size` is "WxH" (the clip's own when nil); `pan` is "DX,DY".
    init(_ path: String, size: String?, pan: String?) throws {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let track = try blocking { try await asset.loadTracks(withMediaType: .video).first }
        guard let track else { throw fail("\(path) has no video") }
        let natural = try blocking { try await track.load(.naturalSize) }
        sourceWidth = Int(natural.width)
        sourceHeight = Int(natural.height)
        let wanted = (size ?? "").split(separator: "x").compactMap { Int($0) }
        width = wanted.count == 2 ? wanted[0] : sourceWidth
        height = wanted.count == 2 ? wanted[1] : sourceHeight
        self.pan = (pan ?? "").split(separator: ",").compactMap { Int($0) }
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        reader.add(output)
        guard reader.startReading() else { throw fail("can't read \(path): \(reader.error?.localizedDescription ?? "?")") }
        var transferOut: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferOut)
        guard let transferOut else { throw fail("no pixel transfer session") }
        transfer = transferOut
    }

    func buffer(_ format: OSType, _ w: Int, _ h: Int) -> CVPixelBuffer? {
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                                    kCVPixelBufferMetalCompatibilityKey as String: true]
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, format, attrs as CFDictionary, &b)
        return b
    }

    /// `frame` in `format` at `w`x`h` (scaled when the size differs).
    func convert(_ frame: CVPixelBuffer, _ format: OSType, _ w: Int, _ h: Int) -> CVPixelBuffer? {
        guard let out = buffer(format, w, h), VTPixelTransferSessionTransferImage(transfer, from: frame, to: out) == noErr else { return nil }
        return out
    }

    func bgra(_ frame: CVPixelBuffer) -> CVPixelBuffer? { convert(frame, kCVPixelFormatType_32BGRA, width, height) }

    /// The next frame, nil at the clip's end.
    func next() -> CVPixelBuffer? {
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
}

/// How close two BGRA images of the same size are (`FrameQuality`).
func benchQuality(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> FrameQuality {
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

/// "mean · p50 · p95 · max" of millisecond timings.
func benchStats(_ v: [Double]) -> String {
    guard !v.isEmpty else { return "—" }
    let s = v.sorted()
    func pct(_ p: Double) -> Double { s[min(s.count - 1, Int(Double(s.count - 1) * p))] }
    return String(format: "mean %.1f ms · p50 %.1f · p95 %.1f · max %.1f", s.reduce(0, +) / Double(s.count), pct(0.5), pct(0.95), s.last ?? 0)
}

/// A score line: "name  mean · worst frame · worst tile  (count)".
func benchLine(_ name: String, _ v: [FrameQuality]) -> String {
    String(format: "  %@ %6.2f · %6.2f · %6.2f  (%d)", name.padding(toLength: 22, withPad: " ", startingAt: 0),
           v.map(\.psnr).reduce(0, +) / Double(max(v.count, 1)), v.map(\.psnr).min() ?? 0, v.map(\.worstTile).min() ?? 0, v.count)
}

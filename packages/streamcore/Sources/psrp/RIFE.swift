import CoreML
import CoreVideo
import Foundation
import StreamCore

// psrp rife <in.mov> --model rife.mlpackage [--frames N] [--size 1920x1080] [--pan DX,DY] [--units all|ane|gpu|cpu]
// The RIFE benchmark (an idea from PushFPS, whose frame generation runs RIFE): Practical-RIFE (hzwer, MIT) converted
// to Core ML by scripts/convert-rife.py, against VideoToolbox's interpolation (what the lane runs). Quality as
// `psrp interpolate --truth`: every other frame is held back and made from its two neighbours, then scored (PSNR:
// mean, worst frame, worst 16x9 tile) next to VideoToolbox's midpoint and repeating the previous frame. Cost: the Core
// ML call alone (the padding to the model's size and the copies around it are timed apart), and where Core ML puts
// the model's operations (Neural Engine, GPU or CPU). --size and --pan as in `psrp predict` (BenchClip). See
// docs/FRAME_INTERPOLATION.md, "RIFE".

private let usage = "usage: psrp rife <in.mov> --model rife.mlpackage [--frames N] [--size 1920x1080] [--pan DX,DY] [--units all|ane|gpu|cpu]"

func rife(_ args: Args) throws {
    guard let input = args.positional.first, let modelPath = args["model"] else { throw fail(usage) }
    let limit = Int(args["frames"] ?? "") ?? .max
    let clip = try BenchClip(input, size: args["size"], pan: args["pan"])
    let width = clip.width, height = clip.height

    let units: [String: MLComputeUnits] = ["all": .all, "ane": .cpuAndNeuralEngine, "gpu": .cpuAndGPU, "cpu": .cpuOnly]
    guard let computeUnits = units[args["units"] ?? "all"] else { throw fail(usage) }
    let rife = try RIFEModel(path: modelPath, units: computeUnits, clip: clip)
    print("RIFE: \(URL(fileURLWithPath: modelPath).lastPathComponent), \(rife.modelWidth)x\(rife.modelHeight) for \(width)x\(height)"
          + (clip.pan.count == 2 ? ", synthetic pan \(clip.pan[0]),\(clip.pan[1]) px a frame" : "")
          + "; compute units \(args["units"] ?? "all"); loaded in \(Int(rife.loadMs)) ms")
    if #available(macOS 14.4, *) { print("operations by device: \(try placement(rife.compiled, rife.config))") }
    let padded = rife.padded, cropped = rife.cropped
    func middle(_ a: CVPixelBuffer, _ b: CVPixelBuffer) throws -> CVPixelBuffer? { try rife.predict(a, b, at: 0.5) }

    let interpolator = FrameInterpolator.isAvailable ? FrameInterpolator() : nil
    var modelTimes: [Double] = [], aroundTimes: [Double] = [], vtTimes: [Double] = []
    var scores: (rife: [FrameQuality], vt: [FrameQuality], repeat: [FrameQuality]) = ([], [], [])
    var previous: (frame: CVPixelBuffer, padded: CVPixelBuffer)?
    var held: CVPixelBuffer?
    var index = 0
    var warmed = false
    while index < limit, let frame = clip.next() {
        defer { index += 1 }
        if index % 2 == 1 { held = frame; continue }
        let prepStart = DispatchTime.now().uptimeNanoseconds
        guard let current = padded(frame) else { throw fail("can't pad a frame") }
        let prep = Double(DispatchTime.now().uptimeNanoseconds - prepStart) / 1e6
        defer { previous = (frame, current) }
        guard let prior = previous, let answer = held, let real = clip.bgra(answer) else { continue }
        if !warmed { // the first calls build the model's plan on the device: not part of the steady cost
            for _ in 0..<3 { _ = try middle(prior.padded, current) }
            warmed = true
        }
        let start = DispatchTime.now().uptimeNanoseconds
        guard let made = try middle(prior.padded, current) else { throw fail("the model gave no image") }
        let modelDone = DispatchTime.now().uptimeNanoseconds
        guard let image = cropped(made) else { throw fail("can't crop the image") }
        let cropMs = Double(DispatchTime.now().uptimeNanoseconds - modelDone) / 1e6
        modelTimes.append(Double(modelDone - start) / 1e6)
        aroundTimes.append(prep + cropMs)
        scores.rife.append(benchQuality(image, real))
        if let a = clip.bgra(prior.frame) { scores.repeat.append(benchQuality(a, real)) }
        if let interpolator {
            let vtStart = DispatchTime.now().uptimeNanoseconds
            if let vt = interpolator.make(previous: prior.frame, current: frame, phases: [0.5], steps: 1)?.first {
                vtTimes.append(Double(DispatchTime.now().uptimeNanoseconds - vtStart) / 1e6)
                if let vtImage = clip.bgra(vt) { scores.vt.append(benchQuality(vtImage, real)) }
            }
        }
    }
    print("frames: \(index) (\(width)x\(height)); in-between images: \(modelTimes.count)")
    print("RIFE, Core ML call:        \(benchStats(modelTimes))")
    print("RIFE, padding + crop (CPU): \(benchStats(aroundTimes))")
    print("VideoToolbox, wall:        \(benchStats(vtTimes))")
    print("PSNR against the real frame, dB: mean · worst frame · worst tile (16x9)  (count)")
    print(benchLine("RIFE midpoint", scores.rife))
    print(benchLine("VideoToolbox midpoint", scores.vt))
    print(benchLine("repeat previous", scores.repeat))
}

/// Practical-RIFE in Core ML (scripts/convert-rife.py) for one clip's frames: pads them to the model's size, runs it
/// at a timestep, and crops back.
final class RIFEModel {
    let model: MLModel
    let compiled: URL
    let config: MLModelConfiguration
    let modelWidth: Int, modelHeight: Int
    let loadMs: Double
    private let clip: BenchClip

    init(path: String, units: MLComputeUnits, clip: BenchClip) throws {
        self.clip = clip
        config = MLModelConfiguration()
        config.computeUnits = units
        let url = URL(fileURLWithPath: path)
        compiled = url.pathExtension == "mlmodelc" ? url : try blocking { try await MLModel.compileModel(at: url) }
        let loadStart = DispatchTime.now().uptimeNanoseconds
        model = try MLModel(contentsOf: compiled, configuration: config)
        loadMs = Double(DispatchTime.now().uptimeNanoseconds - loadStart) / 1e6
        guard let image = model.modelDescription.inputDescriptionsByName["img0"]?.imageConstraint else { throw fail("not a RIFE model: no img0 image input") }
        modelWidth = image.pixelsWide
        modelHeight = image.pixelsHigh
        guard modelWidth >= clip.width, modelHeight >= clip.height else {
            throw fail("the model is \(modelWidth)x\(modelHeight), smaller than \(clip.width)x\(clip.height)")
        }
    }

    /// The frame as BGRA at the model's size: the picture top left, the padding black (as Practical-RIFE pads).
    func padded(_ frame: CVPixelBuffer) -> CVPixelBuffer? {
        guard let small = clip.bgra(frame), let out = clip.buffer(kCVPixelFormatType_32BGRA, modelWidth, modelHeight) else { return nil }
        copyRows(from: small, to: out, width: clip.width, height: clip.height, clearing: true)
        return out
    }

    /// The model's image cut back to the clip's size, as BGRA.
    func cropped(_ made: CVPixelBuffer) -> CVPixelBuffer? {
        guard let out = clip.buffer(kCVPixelFormatType_32BGRA, clip.width, clip.height) else { return nil }
        copyRows(from: made, to: out, width: clip.width, height: clip.height, clearing: false)
        return out
    }

    /// The model's image at `t` (0–1) between two padded frames.
    func predict(_ a: CVPixelBuffer, _ b: CVPixelBuffer, at t: Float) throws -> CVPixelBuffer? {
        let timestep = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float32)
        timestep[0] = NSNumber(value: t)
        let inputs = try MLDictionaryFeatureProvider(dictionary: [
            "img0": MLFeatureValue(pixelBuffer: a), "img1": MLFeatureValue(pixelBuffer: b), "timestep": MLFeatureValue(multiArray: timestep),
        ])
        return try model.prediction(from: inputs).featureValue(for: "middle")?.imageBufferValue
    }

    /// The images at `phases` between two of the clip's NV12 frames, as NV12 at the clip's size (what the renderer takes).
    func make(previous: CVPixelBuffer, current: CVPixelBuffer, phases: [Float]) throws -> [CVPixelBuffer] {
        guard let a = padded(previous), let b = padded(current) else { throw fail("can't pad a frame") }
        return try phases.map { t in
            guard let made = try predict(a, b, at: t), let image = cropped(made),
                  let nv12 = clip.convert(image, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, clip.width, clip.height)
            else { throw fail("RIFE gave no image") }
            return nv12
        }
    }
}

/// Copies the top-left `width`x`height` BGRA pixels of `source` into `destination`, first blacking out the rest of
/// `destination` when `clearing`.
private func copyRows(from source: CVPixelBuffer, to destination: CVPixelBuffer, width: Int, height: Int, clearing: Bool) {
    CVPixelBufferLockBaseAddress(source, .readOnly)
    CVPixelBufferLockBaseAddress(destination, [])
    defer {
        CVPixelBufferUnlockBaseAddress(destination, [])
        CVPixelBufferUnlockBaseAddress(source, .readOnly)
    }
    guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(destination) else { return }
    let fromRow = CVPixelBufferGetBytesPerRow(source), toRow = CVPixelBufferGetBytesPerRow(destination)
    if clearing { memset(to, 0, toRow * CVPixelBufferGetHeight(destination)) }
    for row in 0..<height { memcpy(to + row * toRow, from + row * fromRow, width * 4) }
}

/// How many of the model's operations Core ML prefers to run on each device, e.g. "neural engine 310 · gpu 12".
@available(macOS 14.4, *)
private func placement(_ compiled: URL, _ config: MLModelConfiguration) throws -> String {
    let plan = try blocking { try await MLComputePlan.load(contentsOf: compiled, configuration: config) }
    guard case .program(let program) = plan.modelStructure, let main = program.functions["main"] else { return "unknown" }
    var counts: [String: Int] = [:]
    var offEngine: [String: Int] = [:]
    for operation in main.block.operations {
        guard let device = plan.deviceUsage(for: operation)?.preferred else { continue }
        let name: String
        switch device {
        case .neuralEngine: name = "neural engine"
        case .gpu: name = "gpu"
        case .cpu: name = "cpu"
        @unknown default: name = "other"
        }
        counts[name, default: 0] += 1
        if name != "neural engine", !["const"].contains(operation.operatorName) { offEngine[operation.operatorName, default: 0] += 1 }
    }
    let devices = counts.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: " · ")
    let off = offEngine.sorted { $0.value > $1.value }.prefix(6).map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    return devices + (off.isEmpty ? "" : " (off the Neural Engine: \(off))")
}

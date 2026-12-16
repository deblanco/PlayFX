import CoreML
import CoreVideo
import Foundation
import Metal

/// The frame-generation engines a user can pick for SDR streams: Apple's VideoToolbox (fast; ×4 on fast screens) or
/// RIFE (a neural network, sharper in-between images on real game footage, but 2–5× the cost on the GPU: ×2 only,
/// and the renderer goes back to VideoToolbox when it can't keep up). HDR streams always use MetalFX's engine.
public enum InterpolationEngine: String, Codable, Sendable {
    case videoToolbox
    case rife
}

/// The RIFE models that ship with PlayFX: Practical-RIFE 4.25 (hzwer, MIT) converted to Core ML by
/// scripts/convert-rife.py, one per input size (`rife-<width>x<height>.mlmodelc`, sides multiples of 64), in
/// Models/RIFE of this package; the app bundles them in Contents/Resources/rife.
enum RIFEModels {
    struct Model: Equatable {
        let width: Int
        let height: Int
        let url: URL
    }

    /// Where the models are: $STREAMCORE_RIFE_MODELS, else "rife" in the app's resources, else this package's
    /// Models/RIFE (a dev build or psrp, from the checkout). Nil when none has any.
    static let directory: URL? = {
        let env = ProcessInfo.processInfo.environment["STREAMCORE_RIFE_MODELS"].map { URL(fileURLWithPath: $0) }
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("rife")
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Models/RIFE").standardizedFileURL
        return [env, bundled, checkout].compactMap { $0 }.first { !models(in: $0).isEmpty }
    }()

    /// The models in `directory`, by name.
    static func models(in directory: URL) -> [Model] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            guard let match = name.wholeMatch(of: #/rife-(\d+)x(\d+)\.mlmodelc/#),
                  let width = Int(match.1), let height = Int(match.2) else { return nil }
            return Model(width: width, height: height, url: directory.appendingPathComponent(name))
        }
    }

    /// The smallest model that holds a picture of `size` (the picture top left, the rest padded).
    static func pick(_ size: (width: Int, height: Int), from models: [Model]) -> Model? {
        models.filter { $0.width >= size.width && $0.height >= size.height }.min { $0.width * $0.height < $1.width * $1.height }
    }
}

/// RIFE's in-between images for one size of 8-bit 4:2:0 video-range frames (what the lane gives an SDR engine):
/// the frames converted to RGB in the model's padded size on the GPU, the model run once per phase (Core ML, on the
/// GPU: the Neural Engine can't run its warps, and splitting the network makes it ~3× slower), and its image
/// converted back to the frames' format and size. Errors count against `health`.
final class RIFEInterpolator: MiddleFrameMaker {
    /// Whether this Mac can run it: macOS 15 (the model's operations), not a virtual machine, and models to load.
    static var isAvailable: Bool {
        guard #available(macOS 15.0, iOS 18.0, *) else { return false }
        return !isVirtualMachine && RIFEModels.directory != nil
    }

    static let health = VideoProcessorHealth(feature: "RIFE frame interpolation")

    private struct Loaded {
        let model: MLModel
        let width: Int
        let height: Int
        let inputs: CVPixelBufferPool
    }

    private let health: VideoProcessorHealth
    private let models: [RIFEModels.Model]
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?
    private var pipelines: (toModel: MTLComputePipelineState, luma: MTLComputePipelineState, chroma: MTLComputePipelineState)?
    private var loaded: Loaded?
    private var loadedFor: (width: Int, height: Int)?
    private var outputs: CVPixelBufferPool?

    init(health: VideoProcessorHealth = RIFEInterpolator.health,
         models: [RIFEModels.Model] = RIFEModels.directory.map(RIFEModels.models(in:)) ?? []) {
        self.health = health
        self.models = models
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        if let device {
            CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
            if let library = try? device.makeLibrary(source: Self.shaders, options: nil),
               let toModel = library.makeFunction(name: "rifeFromVideo").flatMap({ try? device.makeComputePipelineState(function: $0) }),
               let luma = library.makeFunction(name: "rifeLuma").flatMap({ try? device.makeComputePipelineState(function: $0) }),
               let chroma = library.makeFunction(name: "rifeChroma").flatMap({ try? device.makeComputePipelineState(function: $0) }) {
                pipelines = (toModel, luma, chroma)
            }
        }
    }

    func prepare(width: Int, height: Int) { _ = load(width, height) }

    func make(previous: CVPixelBuffer, current: CVPixelBuffer, phases: [Float], steps: Int) -> [CVPixelBuffer]? {
        let width = CVPixelBufferGetWidth(current), height = CVPixelBufferGetHeight(current)
        guard let loaded = load(width, height) else { return nil } // counted by `load`
        // Every other way to come out without an image counts too: once RIFE is off, VideoToolbox takes over, where
        // otherwise each size would be dropped in turn and the stream left with no images at all.
        let failed = { () -> [CVPixelBuffer]? in self.health.failed("RIFE at \(width)x\(height): no image"); return nil }
        guard let a = toModel(previous, loaded), let b = toModel(current, loaded) else { return failed() }
        var made: [CVPixelBuffer] = []
        for phase in phases {
            do {
                let timestep = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float32)
                timestep[0] = NSNumber(value: phase)
                guard let middle = loaded.inputs.make() else { return failed() }
                let options = MLPredictionOptions()
                options.outputBackings = ["middle": middle]
                let inputs = try MLDictionaryFeatureProvider(dictionary: [
                    "img0": MLFeatureValue(pixelBuffer: a), "img1": MLFeatureValue(pixelBuffer: b),
                    "timestep": MLFeatureValue(multiArray: timestep),
                ])
                let result = try loaded.model.prediction(from: inputs, options: options)
                guard let image = result.featureValue(for: "middle")?.imageBufferValue,
                      let frame = toVideo(image, like: current) else { return failed() }
                made.append(frame)
            } catch {
                health.failed("RIFE at \(width)x\(height): \(error.localizedDescription)")
                return nil
            }
        }
        return made
    }

    /// The model for frames of this size, loaded (once per size).
    private func load(_ width: Int, _ height: Int) -> Loaded? {
        if let loadedFor, loadedFor == (width, height) { return loaded }
        loadedFor = (width, height)
        loaded = nil
        outputs = nil
        guard let pick = RIFEModels.pick((width, height), from: models) else {
            health.failed("no RIFE model holds \(width)x\(height)")
            return nil
        }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        do {
            let model = try MLModel(contentsOf: pick.url, configuration: config)
            guard let inputs = CVPixelBufferPool.make(kCVPixelFormatType_32BGRA, pick.width, pick.height) else {
                health.failed("RIFE \(pick.width)x\(pick.height): no buffers")
                return nil
            }
            loaded = Loaded(model: model, width: pick.width, height: pick.height, inputs: inputs)
            Log.info(.renderer, "RIFE frame interpolation on for \(width)x\(height) frames (model \(pick.width)x\(pick.height))")
        } catch {
            health.failed("loading RIFE \(pick.width)x\(pick.height): \(error.localizedDescription)")
        }
        return loaded
    }

    /// A video frame as the model takes it: RGB, BGRA at the model's size, the picture top left and black around it.
    private func toModel(_ frame: CVPixelBuffer, _ loaded: Loaded) -> CVPixelBuffer? {
        guard let pipelines, let out = loaded.inputs.make(), let cb = queue?.makeCommandBuffer(),
              let luma = texture(frame, plane: 0, .r8Unorm), let chroma = texture(frame, plane: 1, .rg8Unorm),
              let rgb = texture(out, plane: nil, .bgra8Unorm) else { return nil }
        dispatch(cb, pipelines.toModel, [luma, chroma, rgb], weights: Self.weights(frame), width: loaded.width, height: loaded.height)
        return finish(cb) ? out : nil
    }

    /// The model's image back as a frame like `like` (its format, size and colour attachments).
    private func toVideo(_ image: CVPixelBuffer, like frame: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
        if outputs == nil { outputs = CVPixelBufferPool.make(CVPixelBufferGetPixelFormatType(frame), width, height) }
        guard let pipelines, let out = outputs?.make(), let cb = queue?.makeCommandBuffer(),
              let rgb = texture(image, plane: nil, .bgra8Unorm),
              let luma = texture(out, plane: 0, .r8Unorm), let chroma = texture(out, plane: 1, .rg8Unorm) else { return nil }
        let weights = Self.weights(frame)
        dispatch(cb, pipelines.luma, [rgb, luma], weights: weights, width: width, height: height)
        dispatch(cb, pipelines.chroma, [rgb, chroma], weights: weights, width: width / 2, height: height / 2)
        guard finish(cb) else { return nil }
        CVBufferPropagateAttachments(frame, out)
        return out
    }

    /// The frame's YCbCr matrix as (Kr, Kb): what its attachments say, else what its size implies (`FrameColor`).
    static func weights(_ frame: CVPixelBuffer) -> SIMD2<Float> {
        let w = FrameColor(frame).matrix.weights
        return SIMD2(w.kr, w.kb)
    }

    private func dispatch(_ cb: MTLCommandBuffer, _ pipeline: MTLComputePipelineState, _ textures: [MTLTexture],
                          weights: SIMD2<Float>, width: Int, height: Int) {
        guard let encoder = cb.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(pipeline)
        for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
        var weights = weights
        encoder.setBytes(&weights, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
    }

    private func finish(_ cb: MTLCommandBuffer) -> Bool {
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed
    }

    private func texture(_ buffer: CVPixelBuffer, plane: Int?, _ format: MTLPixelFormat) -> MTLTexture? {
        guard let textureCache else { return nil }
        let width = plane.map { CVPixelBufferGetWidthOfPlane(buffer, $0) } ?? CVPixelBufferGetWidth(buffer)
        let height = plane.map { CVPixelBufferGetHeightOfPlane(buffer, $0) } ?? CVPixelBufferGetHeight(buffer)
        var made: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, format, width, height, plane ?? 0, &made)
                == kCVReturnSuccess, let made else { return nil }
        return CVMetalTextureGetTexture(made)
    }

    /// Video range, with the frame's own matrix both ways (`w` = Kr, Kb): an in-gamut colour comes back as the codes
    /// it started from (the model only moves pixels), so the made images match the real frames around them.
    static let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    static float3 toRGB(float y, float2 c, float2 w) {
        float r = y + 2 * (1 - w.x) * c.y, b = y + 2 * (1 - w.y) * c.x;
        return float3(r, (y - w.x * r - w.y * b) / (1 - w.x - w.y), b);
    }

    static float lumaOf(float3 c, float2 w) { return dot(c, float3(w.x, 1 - w.x - w.y, w.y)); }

    kernel void rifeFromVideo(texture2d<float, access::read> luma [[texture(0)]],
                              texture2d<float, access::read> chroma [[texture(1)]],
                              texture2d<float, access::write> rgb [[texture(2)]],
                              constant float2 &w [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= rgb.get_width() || gid.y >= rgb.get_height()) return;
        if (gid.x >= luma.get_width() || gid.y >= luma.get_height()) { rgb.write(float4(0, 0, 0, 1), gid); return; }
        float y = (luma.read(gid).r - 16.0 / 255.0) * (255.0 / 219.0);
        float2 c = (chroma.read(gid / 2).rg - 128.0 / 255.0) * (255.0 / 224.0);
        rgb.write(float4(saturate(toRGB(y, c, w)), 1), gid);
    }

    kernel void rifeLuma(texture2d<float, access::read> rgb [[texture(0)]],
                         texture2d<float, access::write> luma [[texture(1)]],
                         constant float2 &w [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= luma.get_width() || gid.y >= luma.get_height()) return;
        luma.write(float4(lumaOf(rgb.read(gid).rgb, w) * (219.0 / 255.0) + 16.0 / 255.0), gid);
    }

    kernel void rifeChroma(texture2d<float, access::read> rgb [[texture(0)]],
                           texture2d<float, access::write> chroma [[texture(1)]],
                           constant float2 &w [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= chroma.get_width() || gid.y >= chroma.get_height()) return;
        uint2 p = gid * 2;
        float3 c = (rgb.read(p).rgb + rgb.read(p + uint2(1, 0)).rgb + rgb.read(p + uint2(0, 1)).rgb
                    + rgb.read(p + uint2(1, 1)).rgb) * 0.25;
        float y = lumaOf(c, w);
        float2 cbcr = float2((c.b - y) / (2 * (1 - w.y)), (c.r - y) / (2 * (1 - w.x)));
        chroma.write(float4(cbcr * (224.0 / 255.0) + 128.0 / 255.0, 0, 0), gid);
    }
    """
}

private extension CVPixelBufferPool {
    /// A pool of IOSurface-backed buffers Metal and Core ML can both use.
    static func make(_ format: OSType, _ width: Int, _ height: Int) -> CVPixelBufferPool? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return pool
    }

    func make() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, self, &buffer)
        return buffer
    }
}

import CoreVideo
import Foundation
import Testing
@testable import StreamCore

@Suite struct RIFEModelsTests {
    func model(_ width: Int, _ height: Int) -> RIFEModels.Model {
        RIFEModels.Model(width: width, height: height, url: URL(fileURLWithPath: "/m/rife-\(width)x\(height).mlmodelc"))
    }

    @Test func findsTheModelsByName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rife-models-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["rife-1280x768.mlmodelc", "rife-960x576.mlmodelc", "rife-big.mlmodelc", "other-640x384.mlmodelc", "LICENSE"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let found = RIFEModels.models(in: dir).map { "\($0.width)x\($0.height)" }.sorted()
        #expect(found == ["1280x768", "960x576"])
        #expect(RIFEModels.models(in: dir.appendingPathComponent("missing")).isEmpty)
    }

    @Test func picksTheSmallestModelThatHoldsThePicture() {
        let models = [model(1920, 1088), model(1280, 768), model(960, 576)]
        #expect(RIFEModels.pick((1920, 1080), from: models) == model(1920, 1088))
        #expect(RIFEModels.pick((1280, 720), from: models) == model(1280, 768))
        #expect(RIFEModels.pick((960, 544), from: models) == model(960, 576))
        #expect(RIFEModels.pick((640, 352), from: models) == model(960, 576))
        #expect(RIFEModels.pick((2560, 1440), from: models) == nil)
        #expect(RIFEModels.pick((1280, 720), from: []) == nil)
    }

    /// The package ships its models (Models/RIFE), and a checkout finds them.
    @Test func theCheckoutHasAModelForEachSize() throws {
        let dir = try #require(RIFEModels.directory)
        let sizes = Set(RIFEModels.models(in: dir).map { "\($0.width)x\($0.height)" })
        #expect(sizes.isSuperset(of: ["1920x1088", "1280x768", "960x576"]))
    }
}

@Suite struct RIFEInterpolatorTests {
    /// A dark 640×360 frame with a bright bar from x (and a fixed textured patch top-left).
    func frame(bar x: Int) throws -> CVPixelBuffer {
        try makeNV12(width: 640, height: 360, cb: 128, cr: 128) { px, py in
            if px < 100 && py < 60 { return UInt8(60 + (px * 7 + py * 13) % 120) }
            return px >= x && px < x + 60 ? 220 : 40
        }
    }

    func luma(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        return Int(base[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x])
    }

    @Test(.enabled(if: RIFEInterpolator.isAvailable)) func movesTheBarHalfway() throws {
        let health = VideoProcessorHealth(feature: "RIFE test")
        let rife = RIFEInterpolator(health: health)
        rife.prepare(width: 640, height: 360)
        let a = try frame(bar: 200), b = try frame(bar: 300)
        let made = try #require(rife.make(previous: a, current: b, phases: [0.5], steps: 1))
        let middle = try #require(made.first)
        #expect(made.count == 1 && CVPixelBufferGetWidth(middle) == 640 && CVPixelBufferGetHeight(middle) == 360)
        #expect(CVPixelBufferGetPixelFormatType(middle) == CVPixelBufferGetPixelFormatType(b))
        // The bar sits between: lit at 255–305, dark where it started and where it ends.
        #expect(luma(middle, 280, 200) > 180, "\(luma(middle, 280, 200))")
        #expect(luma(middle, 215, 200) < 90 && luma(middle, 345, 200) < 90)
        // What didn't move comes back as it was (through RGB and back).
        #expect(abs(luma(middle, 40, 30) - luma(a, 40, 30)) <= 4 && abs(luma(middle, 500, 300) - 40) <= 4)
        #expect(health.failures == 0)
    }

    @Test(.enabled(if: RIFEInterpolator.isAvailable)) func makesAnImageForEachPhase() throws {
        let rife = RIFEInterpolator(health: VideoProcessorHealth(feature: "RIFE test"))
        let made = try #require(rife.make(previous: try frame(bar: 200), current: try frame(bar: 320), phases: [0.25, 0.5, 0.75], steps: 2))
        #expect(made.count == 3)
        // The bar moves on with the phase.
        #expect(luma(made[0], 240, 200) > 180 && luma(made[2], 360, 200) > 180 && luma(made[0], 360, 200) < 90)
    }

    @Test func aSizeNoModelHoldsCountsAsAFailure() throws {
        let health = VideoProcessorHealth(feature: "RIFE test")
        let rife = RIFEInterpolator(health: health, models: [])
        #expect(rife.make(previous: try frame(bar: 200), current: try frame(bar: 300), phases: [0.5], steps: 1) == nil)
        #expect(health.failures == 1)
        // Asked again at the same size: not retried, so not counted again.
        #expect(rife.make(previous: try frame(bar: 200), current: try frame(bar: 300), phases: [0.5], steps: 1) == nil)
        #expect(health.failures == 1)
    }

    @Test func aModelThatWontLoadCountsAsAFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rife-broken-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("rife-960x576.mlmodelc"), withIntermediateDirectories: true)
        let health = VideoProcessorHealth(feature: "RIFE test")
        let rife = RIFEInterpolator(health: health, models: RIFEModels.models(in: dir))
        rife.prepare(width: 640, height: 360)
        #expect(health.failures == 1)
        #expect(rife.make(previous: try frame(bar: 200), current: try frame(bar: 300), phases: [0.5], steps: 1) == nil)
    }
}

@Suite struct RIFESettingTests {
    @Test func theEngineSettingDefaultsToVideoToolbox() throws {
        let missing = try JSONDecoder().decode(RenderParams.self, from: Data("{}".utf8))
        #expect(missing.interpolationEngine == .videoToolbox)
        let rife = try JSONDecoder().decode(RenderParams.self, from: Data(#"{"interpolationEngine":"rife"}"#.utf8))
        #expect(rife.interpolationEngine == .rife)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RenderParams.self, from: Data(#"{"interpolationEngine":"x"}"#.utf8)) }
    }

    @Test func rifeOnlyWhenPickedSupportedAndKeepingUp() {
        #expect(StreamRenderer.sdrEngine(wanted: .rife, supported: true, fellBack: false, failed: false) == .rife)
        #expect(StreamRenderer.sdrEngine(wanted: .videoToolbox, supported: true, fellBack: false, failed: false) == .videoToolbox)
        #expect(StreamRenderer.sdrEngine(wanted: .rife, supported: false, fellBack: false, failed: false) == .videoToolbox)
        #expect(StreamRenderer.sdrEngine(wanted: .rife, supported: true, fellBack: true, failed: false) == .videoToolbox)
        #expect(StreamRenderer.sdrEngine(wanted: .rife, supported: true, fellBack: false, failed: true) == .videoToolbox)
    }

    @Test func theStatsNameWhyRIFEIsntMakingImages() {
        #expect(fallbackName(nil) == "" && fallbackName(.unsupported) == "unsupported" && fallbackName(.failed) == "failed")
        #expect(fallbackName(.tooSlow(milliseconds: 31)) == "tooSlow")
    }
}

extension StreamRendererTests {
    /// A 30 fps game in SDR, `frames` of it, each frame drawn twice (a 60 Hz screen) or four times (120 Hz).
    func play(_ r: StreamRenderer, frames: Range<Int>, refreshes: Int = 2, each: ((Int) -> Void)? = nil) throws {
        let frame = 1.0 / 30
        for k in frames {
            r.display(try makeNV12(width: 64, height: 64, y: UInt8(40 + (k * 7) % 150), cb: 128, cr: 128), index: UInt64(k),
                      arrival: Double(k) * frame)
            r.waitForInterpolation()
            for step in 0..<refreshes { _ = try render(r, size: (64, 64), now: Double(k) * frame + Double(step) * frame / Double(refreshes)) }
            each?(k)
        }
    }

    /// Picked, RIFE makes the SDR images, and only the midpoint even on a 120 Hz screen (×2); VideoToolbox makes none.
    @Test func rifeMakesTheMidpointOnly() throws {
        let vt = StandInMaker(), rife = StandInMaker()
        let r = try #require(StreamRenderer(inputWidth: 64, inputHeight: 64, upscaler: nil, interpolation: (true, false),
                                            rife: true, rifeEngine: { rife }, rifeHealth: VideoProcessorHealth(feature: "RIFE test")))
        r.params.upscaler = .bilinear
        r.params.frameInterpolation = true
        r.params.interpolationEngine = .rife
        r.streamFrameRate = 30
        try play(r, frames: 0..<10, refreshes: 4)
        #expect(!rife.asked.isEmpty && rife.asked.allSatisfy { $0.steps == 1 && $0.phases == [0.5] }, "\(rife.asked)")
        #expect(vt.asked.isEmpty)
        #expect(r.pipeline.interpolation == .on && r.pipeline.engine == .rife && r.pipeline.rifeFallback == nil)
        #expect(r.rifeSupported)
    }

    /// RIFE slower than the game allows at the stream's only size: VideoToolbox takes over for the stream, the stats say
    /// why and at what cost; picking RIFE again tries it again.
    @Test func goesBackToVideoToolboxWhenRIFECantKeepUp() throws {
        let vt = StandInMaker(), rife = StandInMaker(delay: 0.03) // a 30 fps game allows 25 ms
        let r = try #require(StreamRenderer(inputWidth: 64, inputHeight: 64, upscaler: nil, interpolation: (true, false),
                                            engines: ({ vt }, nil), rife: true, rifeEngine: { rife },
                                            rifeHealth: VideoProcessorHealth(feature: "RIFE test")))
        r.params.upscaler = .bilinear
        r.params.frameInterpolation = true
        r.params.interpolationEngine = .rife
        r.streamFrameRate = 30
        try play(r, frames: 0..<24)
        #expect(r.pipeline.engine == .videoToolbox)
        guard case .tooSlow(let ms) = r.pipeline.rifeFallback else { Issue.record("\(String(describing: r.pipeline.rifeFallback))"); return }
        #expect(ms >= 25)
        #expect(!vt.asked.isEmpty && rife.asked.count >= TooSlow.window + 2)
        #expect(r.pipeline.interpolation == .on)
        // The setting moved away and back: RIFE gets another go.
        r.params.interpolationEngine = .videoToolbox
        try play(r, frames: 24..<26)
        #expect(r.pipeline.rifeFallback == nil)
        r.params.interpolationEngine = .rife
        let before = rife.asked.count
        try play(r, frames: 26..<30)
        #expect(r.pipeline.engine == .rife && rife.asked.count > before)
    }

    /// RIFE picked where it can't run, or after it kept failing: VideoToolbox makes the images, and the stats say why.
    @Test func saysWhyRIFEIsntRunning() throws {
        let vt = StandInMaker()
        let unsupported = try #require(StreamRenderer(inputWidth: 64, inputHeight: 64, upscaler: nil, interpolation: (true, false),
                                                      engines: ({ vt }, nil), rife: false))
        unsupported.params.upscaler = .bilinear
        unsupported.params.frameInterpolation = true
        unsupported.params.interpolationEngine = .rife
        unsupported.streamFrameRate = 30
        try play(unsupported, frames: 0..<6)
        #expect(!unsupported.rifeSupported && unsupported.pipeline.rifeFallback == .unsupported)
        #expect(unsupported.pipeline.engine == .videoToolbox && !vt.asked.isEmpty)

        let health = VideoProcessorHealth(feature: "RIFE test", budget: 1)
        health.failed("test")
        let failed = try #require(StreamRenderer(inputWidth: 64, inputHeight: 64, upscaler: nil, interpolation: (true, false),
                                                 engines: ({ StandInMaker() }, nil), rife: true, rifeEngine: { StandInMaker() },
                                                 rifeHealth: health))
        failed.params.upscaler = .bilinear
        failed.params.frameInterpolation = true
        failed.params.interpolationEngine = .rife
        failed.streamFrameRate = 30
        try play(failed, frames: 0..<4)
        #expect(failed.pipeline.rifeFallback == .failed && failed.pipeline.engine == .videoToolbox)
        // Not picked: nothing to say.
        failed.params.interpolationEngine = .videoToolbox
        try play(failed, frames: 4..<6)
        #expect(failed.pipeline.rifeFallback == nil)
    }
}

extension InterpolationLaneTests {
    /// SDR pairs go to the engine asked for (the other one's models let go), HDR pairs to MetalFX's whatever is asked.
    @Test func pairsGoToTheEngineAskedFor() throws {
        let device = try #require(device)
        var built = (vt: 0, rife: 0)
        let vt = StandInMaker(), rife = StandInMaker(), hdr = StandInMaker()
        let lane = try #require(InterpolationLane(device: device, rifeHealth: VideoProcessorHealth(feature: "RIFE test"),
                                                  engine: { built.vt += 1; return vt }, hdrEngine: { hdr },
                                                  rifeEngine: { built.rife += 1; return rife }))
        var made: [InterpolationLane.Image] = []
        lane.onImage = { made.append($0) }
        let half = [InBetween.Image(phase: 0.5, time: 1)]
        func submit(_ engine: InterpolationEngine, hdr: Bool = false) throws {
            let a = hdr ? try makeHDRFrame(width: 640, height: 360, y: 400) : try frame(bar: 200)
            let b = hdr ? try makeHDRFrame(width: 640, height: 360, y: 420) : try frame(bar: 220)
            #expect(lane.submit(previous: a, current: b, between: half, steps: 1, size: (640, 360), engine: engine))
            lane.waitUntilIdle()
        }
        try submit(.rife)
        try submit(.rife)
        #expect(rife.asked.count == 2 && vt.asked.isEmpty && made.map(\.engine) == [.rife, .rife])
        try submit(.videoToolbox)
        #expect(vt.asked.count == 1 && made.last?.engine == .videoToolbox)
        try submit(.rife) // RIFE's engine was let go meanwhile: a fresh one
        #expect(built.rife == 2 && built.vt == 1)
        try submit(.rife, hdr: true)
        #expect(hdr.asked.count == 1 && made.last?.engine == .videoToolbox)
        #expect(!lane.isBroken((640, 360), engine: .rife) && !lane.rifeHasFailed)
    }
}

extension RIFEInterpolatorTests {
    func chroma(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int) -> (cb: Int, cr: Int) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let i = (y / 2) * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + (x / 2) * 2
        return (Int(base[i]), Int(base[i + 1]))
    }

    /// A saturated colour in a BT.601-tagged stream comes back as it went in: the frame's own matrix both ways, not
    /// BT.709's (which would push it out of RGB, clip it, and shift it in the made images).
    @Test(.enabled(if: RIFEInterpolator.isAvailable)) func keepsTheStreamsOwnColours() throws {
        let rife = RIFEInterpolator(health: VideoProcessorHealth(feature: "RIFE test"))
        // BT.601 saturated red: Y 81, Cb 90, Cr 240.
        func red() throws -> CVPixelBuffer {
            try makeNV12(width: 640, height: 360, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4, luma: { _, _ in 81 },
                         chroma: { _, _ in (90, 240) })
        }
        #expect(RIFEInterpolator.weights(try red()) == SIMD2(0.299, 0.114))
        let made = try #require(rife.make(previous: try red(), current: try red(), phases: [0.5], steps: 1)?.first)
        #expect(abs(luma(made, 320, 180) - 81) <= 2)
        let c = chroma(made, 320, 180)
        #expect(abs(c.cb - 90) <= 2 && abs(c.cr - 240) <= 2, "\(c)")
    }
}

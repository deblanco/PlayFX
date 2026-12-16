import CoreGraphics
import CoreVideo
import Foundation
import QuartzCore
import StreamCore

// psrp replay <clip.mov> [--engine vt|rife] [--seconds 20] [--hz 60] [--stream-fps 60]
// Plays a recorded stream (a 60 fps clip from `/record`) through the app's renderer in real time, without a console:
// each frame handed over at its moment, the screen drawn offscreen `--hz` times a second at the stream's size (so no
// upscaling), frame interpolation on with the given engine. Every second it prints what the stats line would: the
// state, the engine and why not RIFE, the size images are made at, their cost and the display delay.

func replay(_ args: Args) throws {
    let usage = "usage: psrp replay <clip.mov> [--engine vt|rife] [--seconds 20] [--hz 60] [--stream-fps 60]"
    guard let path = args.positional.first else { throw fail(usage) }
    let engines: [String: InterpolationEngine] = ["vt": .videoToolbox, "rife": .rife]
    guard let engine = engines[args["engine"] ?? "vt"] else { throw fail(usage) }
    let seconds = Double(args["seconds"] ?? "") ?? 20
    let hz = Double(args["hz"] ?? "") ?? 60
    let streamFps = Double(args["stream-fps"] ?? "") ?? 60
    let clip = try BenchClip(path, size: nil, pan: nil)
    guard let renderer = StreamRenderer(inputWidth: clip.width, inputHeight: clip.height) else { throw fail("no Metal device") }
    renderer.showsTestPattern = false
    var params = RenderParams()
    params.upscaler = .bilinear
    params.sharpness = 0
    params.frameInterpolation = true
    params.interpolationEngine = engine
    renderer.params = params
    renderer.streamFrameRate = streamFps
    print("replay: \(clip.width)x\(clip.height) at \(Int(streamFps)) fps, drawn at \(Int(hz)) Hz, engine \(engine.rawValue)"
          + (engine == .rife ? " (RIFE available: \(renderer.rifeSupported))" : ""))

    let start = CACurrentMediaTime()
    var index: UInt64 = 0
    var nextDraw = start, nextReport = start + 1
    while CACurrentMediaTime() - start < seconds {
        let now = CACurrentMediaTime()
        // Every frame due by now, at its moment on the stream's clock.
        while start + Double(index) / streamFps <= now {
            guard let frame = clip.next() else { return }
            renderer.display(frame, index: index, arrival: CACurrentMediaTime())
            index += 1
        }
        if now >= nextDraw {
            _ = renderer.snapshot(width: clip.width, height: clip.height)
            nextDraw += 1 / hz
        }
        if now >= nextReport {
            let p = renderer.pipeline
            let why: String = switch p.rifeFallback {
            case nil: ""
            case .unsupported: " (RIFE unavailable)"
            case .failed: " (RIFE failed)"
            case .tooSlow(let ms): " (RIFE too slow: \(Int(ms)) ms)"
            }
            let size = renderer.interpolationSize.map { "\($0.width)x\($0.height)" } ?? "-"
            print(String(format: "%5.1fs  %@ %@%@  at %@  cost %.1f ms  delay %.1f ms  game %.0f fps",
                         now - start, p.interpolation.rawValue, p.engine.rawValue, why, size,
                         renderer.interpolationCostMilliseconds, renderer.pacingDelayMilliseconds,
                         p.gameFps))
            nextReport += 1
        }
        let wake = min(nextDraw, start + Double(index) / streamFps, nextReport)
        let wait = wake - CACurrentMediaTime()
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
}

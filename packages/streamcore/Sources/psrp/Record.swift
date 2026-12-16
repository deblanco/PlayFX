import AVFoundation
import CoreVideo
import Foundation
import StreamCore

/// `/record?name=clip.mov&seconds=20`: the stream's decoded frames as they arrive, to ProRes 422 HQ (near lossless,
/// so the console's own picture, compression and all, is what's kept), timed by arrival. The source for offline
/// work on real footage: the mode comparison (`psrp showcase`), the interpolation benches.
final class FrameRecorder: @unchecked Sendable {
    /// Where recordings go: ~/Movies/psrp.
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/psrp")

    private let url: URL
    private let queue = DispatchQueue(label: "psrp.record")
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var start: UInt64?
    private(set) var written = 0
    private(set) var dropped = 0

    init(url: URL) { self.url = url }

    /// Appends `frame` at its arrival time; the first frame sets the size and time zero.
    func append(_ frame: CVPixelBuffer) {
        let now = DispatchTime.now().uptimeNanoseconds
        queue.async { [self] in
            if writer == nil {
                guard let made = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
                let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.proRes422HQ,
                                               AVVideoWidthKey: CVPixelBufferGetWidth(frame),
                                               AVVideoHeightKey: CVPixelBufferGetHeight(frame)]
                let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
                videoInput.expectsMediaDataInRealTime = true
                adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput)
                made.add(videoInput)
                made.startWriting()
                made.startSession(atSourceTime: .zero)
                (writer, input, start) = (made, videoInput, now)
            }
            guard let input, let adaptor, let start, input.isReadyForMoreMediaData else { dropped += 1; return }
            let time = CMTime(value: CMTimeValue(now - start), timescale: 1_000_000_000)
            if adaptor.append(frame, withPresentationTime: time) { written += 1 } else { dropped += 1 }
        }
    }

    /// Ends the file; returns once it's written.
    func finish() {
        queue.sync {
            guard let writer, let input else { return }
            input.markAsFinished()
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
        }
    }
}

extension Controller {
    /// Records the next `seconds` of frames to `url`, then reports it in the events ("recorded …").
    func record(to url: URL, seconds: Double) {
        try? FileManager.default.createDirectory(at: FrameRecorder.directory, withIntermediateDirectories: true)
        let path = url.path
        let recorder = FrameRecorder(url: url)
        session.onFrame = { frame, _ in recorder.append(frame) }
        log("[record] \(path) for \(seconds) s…")
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
            session.onFrame = nil
            recorder.finish()
            let line = "recorded \(recorder.written) frames to \(path) (\(recorder.dropped) dropped)"
            log("[record] \(line)")
            queue.async { self.events.append(line) }
        }
    }
}

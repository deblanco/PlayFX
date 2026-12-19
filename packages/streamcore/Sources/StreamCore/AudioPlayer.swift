import AVFoundation
#if os(macOS) || targetEnvironment(macCatalyst)
import CoreAudio
#endif
import os

/// Plays interleaved Int16 PCM pushed from the engine's Opus decoder with low latency.
public final class AudioPlayer {
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var lock = os_unfair_lock()
    private var ring = AudioRing()
    /// Engine changes come from the engine's audio thread (`configure`) and the host's command thread
    /// (`apply`); AVAudioEngine can't take them at once. Recursive: `configure` applies the output.
    private let control = NSRecursiveLock()
    /// Which device the output is on, and whether it follows macOS's default.
    private var route = OutputRoute()
    private let devices: OutputDevices
    private var stopWatching: () -> Void = {}
    private var stopWatchingEngine: () -> Void = {}

    public convenience init() { self.init(devices: .coreAudio) }

    init(devices: OutputDevices) {
        self.devices = devices
        stopWatching = devices.watchDefault { [weak self] in self?.defaultOutputChanged() }
        stopWatchingEngine = devices.watchEngine(engine) { [weak self] in self?.engineReconfigured() }
    }

    deinit {
        stopWatching()
        stopWatchingEngine()
        stop()
    }

    /// The user switched the Mac's output: follow it if that's what was chosen.
    private func defaultOutputChanged() {
        control.lock()
        defer { control.unlock() }
        guard let device = route.defaultChanged(playing: source != nil, systemDefault: devices.systemDefault) else { return }
        setDevice(device)
        Log.info(.session, "Sound output: following the system default to its new device")
    }

    /// Restarts that fail (a Bluetooth headset still switching modes) are tried again this often, this many times.
    static let restartRetryDelay: TimeInterval = 0.25
    static let restartAttempts = 8

    /// macOS stopped the engine because its device's format changed: a Bluetooth headset switching to its
    /// headset mode as the microphone opens, or another output whose format changes then. Left alone the stream
    /// stays silent until it restarts (issue #11). A failed restart is tried again a few times, as no further
    /// notice may come.
    private func engineReconfigured(attempt: Int = 1) {
        control.lock()
        defer { control.unlock() }
        guard source != nil else { return }
        let status = devices.restart(engine)
        if status == noErr {
            Log.info(.session, "Sound output: restarted after the device's format changed")
        } else if attempt < Self.restartAttempts {
            devices.later(Self.restartRetryDelay) { [weak self] in self?.engineReconfigured(attempt: attempt + 1) }
        } else {
            Log.warning(.session, "Sound output couldn't restart after the device's format changed (\(status))")
        }
    }

    public func configure(channels: Int, sampleRate: Double) {
        control.lock()
        defer { control.unlock() }
        stop()
        os_unfair_lock_lock(&lock)
        ring = AudioRing(channels: channels, sampleRate: sampleRate)
        os_unfair_lock_unlock(&lock)

        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                          channels: AVAudioChannelCount(ring.channels), interleaved: false) else { return }
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, bufferList in
            self?.render(frames: Int(frameCount), into: UnsafeMutableAudioBufferListPointer(bufferList))
            return noErr
        }
        source = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        apply(AudioOutput.current)
        do { try engine.start() } catch {
            FileHandle.standardError.write(Data("[audio] engine start failed: \(error)\n".utf8))
        }
    }

    /// Volume at once; a different output device restarts the engine briefly. A device that's no longer
    /// connected falls back to the system default.
    public func apply(_ output: AudioOutput) {
        control.lock()
        defer { control.unlock() }
        engine.mainMixerNode.outputVolume = output.volume
        let wanted = output.deviceUID.flatMap(AudioOutput.deviceID(uid:))
        guard let device = route.choose(wanted, systemDefault: devices.systemDefault) else { return }
        let status = setDevice(device)
        if status == noErr { route.didSet(wanted) }
        Log.info(.session, "Sound output: \(output.deviceUID == nil ? "system default" : "chosen device")\(status == noErr ? "" : " (failed: \(status))")")
    }

    /// Points the output at `device`. Under `control`.
    @discardableResult
    private func setDevice(_ device: AudioDeviceID) -> OSStatus { devices.setDevice(engine, device) }

    public func push(_ pcm: UnsafePointer<Int16>, frames: Int) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        ring.push(pcm, frames: frames)
    }

    public func stop() {
        control.lock()
        defer { control.unlock() }
        if let source {
            engine.stop()
            engine.detach(source)
            self.source = nil
        }
    }

    func render(frames: Int, into buffers: UnsafeMutableAudioBufferListPointer) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        ring.render(frames: frames, into: buffers.lazy.map { $0.mData?.assumingMemoryBound(to: Float.self) })
    }
}

/// Which device the stream's sound goes to: the decisions behind `AudioPlayer`, apart from CoreAudio so they're
/// tested without the Mac's outputs. A chosen device is set once; the system default is followed as macOS
/// switches (setting the unit's device once would pin it to whatever was the default then).
struct OutputRoute {
    /// The device set explicitly on the output (nil = the system default).
    private(set) var appliedDevice: AudioDeviceID?
    private(set) var followingDefault = true

    /// For a new choice (`wanted` nil = the system default, or a chosen device that's gone): the device to point
    /// the output at, or nil when it's already there.
    mutating func choose(_ wanted: AudioDeviceID?, systemDefault: () -> AudioDeviceID) -> AudioDeviceID? {
        followingDefault = wanted == nil
        guard wanted != appliedDevice else { return nil }
        return wanted ?? systemDefault()
    }

    /// The output now points at what `choose` gave for `wanted`.
    mutating func didSet(_ wanted: AudioDeviceID?) { appliedDevice = wanted }

    /// macOS's default output changed: the device to follow it to, or nil when the output stays where it is.
    func defaultChanged(playing: Bool, systemDefault: () -> AudioDeviceID) -> AudioDeviceID? {
        guard followingDefault, playing else { return nil }
        return systemDefault()
    }
}

/// The Mac's side of the output choice: CoreAudio in the app, a stand-in in tests (CI's VM has no outputs to
/// switch between).
struct OutputDevices {
    /// macOS's default output now.
    let systemDefault: () -> AudioDeviceID
    /// Calls `changed` whenever macOS's default output changes, until the returned function is called.
    let watchDefault: (_ changed: @escaping () -> Void) -> () -> Void
    /// Points the engine's output unit at `device`, pausing the engine around it.
    let setDevice: (_ engine: AVAudioEngine, _ device: AudioDeviceID) -> OSStatus
    /// Calls `changed` whenever `engine`'s configuration changes (macOS then stops it), until the returned function
    /// is called. Never on the notice's own queue: AVAudioEngine can deadlock when it's restarted or freed there.
    var watchEngine: (_ engine: AVAudioEngine, _ changed: @escaping () -> Void) -> () -> Void = { _, _ in {} }
    /// Starts `engine` again after a configuration change, on its device's new format.
    var restart: (_ engine: AVAudioEngine) -> OSStatus = { _ in noErr }
    /// Runs `work` after `delay` seconds, on the queue `watchEngine` calls back on.
    var later: (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void = { delay, work in
        engineEvents.asyncAfter(deadline: .now() + delay, execute: work)
    }
    /// Where engine changes are handled, off AVAudioEngine's own queue.
    static let engineEvents = DispatchQueue(label: "playfx.audio.engine-events")

    #if os(macOS)
    static let coreAudio = OutputDevices(
        systemDefault: {
            var address = defaultOutputAddress
            var id = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
            return id
        },
        watchDefault: { changed in
            let listener: AudioObjectPropertyListenerBlock = { _, _ in changed() }
            var address = defaultOutputAddress
            guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener) == noErr
            else { return {} }
            return {
                var address = defaultOutputAddress
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
            }
        },
        setDevice: { engine, device in
            guard let unit = engine.outputNode.audioUnit else { return kAudioUnitErr_Uninitialized }
            var device = device
            let running = engine.isRunning
            if running { engine.pause() }
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &device, UInt32(MemoryLayout<AudioDeviceID>.size))
            if running { try? engine.start() }
            return status
        },
        watchEngine: { engine, changed in
            let center = NotificationCenter.default
            let observer = center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
                engineEvents.async(execute: changed)
            }
            return { center.removeObserver(observer) }
        },
        restart: { engine in
            guard !engine.isRunning else { return noErr }
            // The mixer's link to the output still has the old hardware format: take the new one.
            let hardware = engine.outputNode.outputFormat(forBus: 0)
            engine.connect(engine.mainMixerNode, to: engine.outputNode,
                           format: hardware.sampleRate > 0 && hardware.channelCount > 0 ? hardware : nil)
            do { try engine.start() } catch { return OSStatus((error as NSError).code) }
            return noErr
        })

    private static var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
    #else
    /// iOS: the output follows the system's route (AVAudioSession), which the app can't point at a device. The engine
    /// stops itself on an interruption (a call, Siri) and on a route change that changes the hardware format (a
    /// Bluetooth headset): both count as a change of the default, and "pointing" the output restarts the engine.
    static let coreAudio = OutputDevices(
        systemDefault: { 0 },
        watchDefault: { changed in
            let center = NotificationCenter.default
            let observers = [
                center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { _ in changed() },
                center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
                    let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
                    if type == .ended { changed() }
                },
            ]
            return { observers.forEach(center.removeObserver) }
        },
        setDevice: { engine, _ in
            guard !engine.isRunning else { return noErr }
            do { try engine.start() } catch { return OSStatus((error as NSError).code) }
            return noErr
        })
    #endif
}

/// Interleaved Float ring buffer behind AudioPlayer: prebuffers before starting, bounds latency by
/// dropping the oldest audio, and rebuffers after an underrun. Not thread-safe (AudioPlayer locks).
struct AudioRing {
    let channels: Int
    /// Frames (samples per channel) to accumulate before starting, and the cap before dropping old audio.
    let prebuffer: Int
    let maxBuffered: Int
    private(set) var storage: [Float]
    private(set) var readIndex = 0
    /// Buffered samples (all channels).
    private(set) var count = 0
    private(set) var started = false

    init() {
        channels = 2
        prebuffer = 0
        maxBuffered = 0
        storage = []
    }

    init(channels: Int, sampleRate: Double) {
        self.channels = max(1, channels)
        prebuffer = Int(sampleRate * 0.03)   // 30 ms
        maxBuffered = Int(sampleRate * 0.12) // 120 ms
        storage = [Float](repeating: 0, count: Int(sampleRate) * self.channels) // 1 s capacity
    }

    mutating func push(_ pcm: UnsafePointer<Int16>, frames: Int) {
        let samples = frames * channels
        guard !storage.isEmpty else { return }
        let cap = storage.count
        for i in 0..<samples {
            if count == cap { readIndex = (readIndex + 1) % cap; count -= 1 }
            storage[(readIndex + count) % cap] = Float(pcm[i]) / 32768
            count += 1
        }
        // Keep latency bounded: drop the oldest audio if we fell behind.
        let maxSamples = maxBuffered * channels
        if count > maxSamples {
            let drop = count - maxSamples
            readIndex = (readIndex + drop) % cap
            count -= drop
        }
    }

    /// Writes `frames` frames into one non-interleaved buffer per channel (silence when not started
    /// or underrunning) and consumes what was played.
    mutating func render<Outputs: Sequence>(frames: Int, into outputs: Outputs)
    where Outputs.Element == UnsafeMutablePointer<Float>? {
        if !started, count >= prebuffer * channels { started = true }
        let available = started ? min(frames, count / channels) : 0
        let cap = storage.count
        for (ch, out) in outputs.enumerated() {
            guard let out else { continue }
            for f in 0..<frames {
                out[f] = f < available && ch < channels ? storage[(readIndex + f * channels + ch) % cap] : 0
            }
        }
        readIndex = (readIndex + available * channels) % max(cap, 1)
        count -= available * channels
        if available < frames { started = false } // underrun: rebuffer
    }
}

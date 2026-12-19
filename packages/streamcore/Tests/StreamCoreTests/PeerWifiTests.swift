import Foundation
import Testing
@testable import StreamCore

extension Serial {
    /// PeerWifi's hooks are global, so these run one at a time.
    @Suite struct PeerWifiTests {
        @Test func tellsTheStatesApart() {
            #expect(PeerWifi.state(interfaceUp: nil, markerExists: false) == .absent)
            #expect(PeerWifi.state(interfaceUp: nil, markerExists: true) == .absent)
            #expect(PeerWifi.state(interfaceUp: true, markerExists: false) == .active)
            #expect(PeerWifi.state(interfaceUp: false, markerExists: false) == .off)
            #expect(PeerWifi.state(interfaceUp: false, markerExists: true) == .paused)
            // macOS switched it back on and the helper hasn't noticed yet: still ours, still paused.
            #expect(PeerWifi.state(interfaceUp: true, markerExists: true) == .paused)
        }

        @Test func readsTheRealInterface() {
            // Whatever this Mac has, reading it works and gives a state.
            let saved = PeerWifi.interfaceUp
            defer { PeerWifi.interfaceUp = saved }
            _ = PeerWifi.interfaceUp()
            #expect(PeerWifi.State(rawValue: PeerWifi.state.rawValue) != nil)
        }

        static func object(_ p: UnsafeMutablePointer<CChar>) throws -> [String: Any] {
            defer { sc_free(p) }
            return try #require(try JSONSerialization.jsonObject(with: Data(String(cString: p).utf8)) as? [String: Any])
        }

        #if APPSTORE
        /// The App Store edition: no pause and no process, only the state.
        @Test func theStoreEditionNeverPauses() throws {
            let saved = PeerWifi.interfaceUp
            defer { PeerWifi.interfaceUp = saved }
            for up in [true, false, nil] as [Bool?] {
                PeerWifi.interfaceUp = { up }
                let state: PeerWifi.State = up.map { $0 ? .active : .off } ?? .absent
                #expect(PeerWifi.pause() == .failed("Steady Wi-Fi isn't available in the App Store edition"))
                #expect(PeerWifi.state == state)
                #expect(PeerWifi.resume() == state)
            }
        }

        @Test func theStoreBridgeSaysWhy() throws {
            let saved = PeerWifi.interfaceUp
            defer { PeerWifi.interfaceUp = saved }
            PeerWifi.interfaceUp = { true }
            #expect(try Self.object(sc_peer_wifi_status())["state"] as? String == "active")
            let paused = try Self.object(sc_peer_wifi_set_paused(true))
            #expect(paused as NSDictionary == ["error": "Steady Wi-Fi isn't available in the App Store edition"] as NSDictionary)
            let resumed = try Self.object(sc_peer_wifi_set_paused(false))
            #expect(resumed as NSDictionary == ["state": "active", "outcome": "done"] as NSDictionary)
        }
        #else
        /// Fakes the interface and the AppleScript runner, with a marker in a temporary folder.
        final class Fixture {
            var up: Bool? = true
            var scripts: [String] = []
            var reply: (status: Int32, error: String) = (0, "")
            /// What `state` said while the password prompt was open.
            var stateDuringPrompt: PeerWifi.State?
            var waits = 0
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("playfx-awdl-test-\(UUID().uuidString)").path
            private let saved = (PeerWifi.interfaceUp, PeerWifi.runAppleScript, PeerWifi.markerPath, PeerWifi.wait)

            init() {
                PeerWifi.markerPath = marker
                PeerWifi.interfaceUp = { [unowned self] in up }
                PeerWifi.runAppleScript = { [unowned self] script in
                    scripts.append(script)
                    stateDuringPrompt = PeerWifi.state
                    return reply
                }
                PeerWifi.wait = { [unowned self] _ in waits += 1 }
            }

            deinit {
                try? FileManager.default.removeItem(atPath: marker)
                (PeerWifi.interfaceUp, PeerWifi.runAppleScript, PeerWifi.markerPath, PeerWifi.wait) = saved
            }

            var markerExists: Bool { FileManager.default.fileExists(atPath: marker) }
        }

        @Test func asksOnceAndStartsTheHelperAsRoot() {
            let fixture = Fixture()
            #expect(PeerWifi.pause() == .done)
            // While the prompt was open nothing was paused yet, though the marker already existed.
            #expect(fixture.stateDuringPrompt == .active)
            #expect(fixture.markerExists)
            #expect(PeerWifi.state == .paused)
            let script = fixture.scripts.first ?? ""
            #expect(fixture.scripts.count == 1)
            #expect(script.hasSuffix("with administrator privileges"))
            #expect(script.contains("with prompt \"PlayFX wants to pause AirDrop and Handoff"))
            #expect(script.contains("[ -e \(fixture.marker) ]"))
            #expect(script.contains("/bin/kill -0 \(getpid())"))
            #expect(script.contains("/sbin/ifconfig awdl0 down") && script.contains("/sbin/ifconfig awdl0 up"))
            #expect(script.contains("> /dev/null 2>&1 &\"")) // in the background, so the prompt returns
            // Already paused: no second prompt.
            #expect(PeerWifi.pause() == .done)
            #expect(fixture.scripts.count == 1)
            #expect(PeerWifi.resume() == .active)
            #expect(!fixture.markerExists)
            #expect(PeerWifi.state == .active)
        }

        @Test func resumingWaitsUntilAWDLIsBack() {
            let fixture = Fixture()
            #expect(PeerWifi.pause() == .done)
            fixture.up = false // held down by the helper
            // The helper switches it back on a few checks after the marker goes.
            var checks = 0
            PeerWifi.interfaceUp = {
                checks += 1
                return checks > 3
            }
            #expect(PeerWifi.resume() == .active) // not "off", the moment in between
            #expect(fixture.waits == 3)
            // A helper that never brings it back: give up after 1.5 s and say what's true.
            PeerWifi.interfaceUp = { false }
            FileManager.default.createFile(atPath: fixture.marker, contents: nil)
            #expect(PeerWifi.resume() == .off)
            #expect(fixture.waits == 3 + 15)
            // Nothing of ours to resume: no waiting.
            #expect(PeerWifi.resume() == .off)
            #expect(fixture.waits == 18)
        }

        @Test func onlyPlainPathsReachTheRootCommand() {
            #expect(PeerWifi.isPlainPath("/var/folders/7h/x_y-1/T/playfx-awdl-42"))
            #expect(!PeerWifi.isPlainPath("relative/path"))
            #expect(!PeerWifi.isPlainPath("/tmp/a b"))
            #expect(!PeerWifi.isPlainPath("/tmp/a';rm -rf /;'"))
            #expect(!PeerWifi.isPlainPath("/tmp/ä"))
            let fixture = Fixture()
            PeerWifi.markerPath = "/tmp/has space"
            #expect(PeerWifi.pause() == .failed("Unexpected temporary folder /tmp/has space"))
            #expect(fixture.scripts.isEmpty)
        }

        @Test func aDoubleClickAsksOnce() {
            let fixture = Fixture()
            let slow = PeerWifi.runAppleScript
            PeerWifi.runAppleScript = { script in
                Thread.sleep(forTimeInterval: 0.2) // the prompt stays open a moment
                return slow(script)
            }
            let group = DispatchGroup()
            var outcomes: [PeerWifi.Outcome] = []
            let lock = NSLock()
            for _ in 0..<2 {
                DispatchQueue.global().async(group: group) {
                    let outcome = PeerWifi.pause()
                    lock.withLock { outcomes.append(outcome) }
                }
            }
            group.wait()
            #expect(outcomes == [.done, .done])
            #expect(fixture.scripts.count == 1)
            #expect(PeerWifi.state == .paused)
        }

        @Test func aDismissedPromptChangesNothing() {
            let fixture = Fixture()
            fixture.reply = (1, "execution error: User canceled. (-128)\n")
            #expect(PeerWifi.pause() == .cancelled)
            #expect(!fixture.markerExists)
            #expect(PeerWifi.state == .active)
        }

        @Test func reportsFailures() {
            let fixture = Fixture()
            fixture.reply = (1, "  execution error: something else (-1)\n")
            #expect(PeerWifi.pause() == .failed("execution error: something else (-1)"))
            #expect(!fixture.markerExists)
            fixture.reply = (2, "")
            #expect(PeerWifi.pause() == .failed("osascript exited with 2"))
            PeerWifi.markerPath = "/nonexistent-folder/marker"
            #expect(PeerWifi.pause() == .failed("Couldn't create /nonexistent-folder/marker"))
        }

        @Test func pausesEvenWhenMacOSHasItOffForAMoment() {
            // macOS switches AWDL off and on by itself: asked to pause, keep it off from now on.
            let fixture = Fixture()
            fixture.up = false
            #expect(PeerWifi.pause() == .done)
            #expect(fixture.scripts.count == 1)
            #expect(PeerWifi.state == .paused)
        }

        @Test func leavesItAloneWithoutAWDL() {
            let fixture = Fixture()
            fixture.up = nil
            #expect(PeerWifi.pause() == .done)
            #expect(fixture.scripts.isEmpty)
            #expect(PeerWifi.state == .absent)
        }

        /// The real helper loop, without root, switching a stand-in `ifconfig` that logs what it's asked: the loop
        /// is seen keeping AWDL off (two rounds), then ending by itself and switching it back on. Each wait is
        /// bounded, so a helper that stops at once or never stops fails instead of passing or hanging.
        final class Helper {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("playfx-awdl-log-\(UUID().uuidString)").path
            let tool = FileManager.default.temporaryDirectory.appendingPathComponent("playfx-ifconfig-\(UUID().uuidString)").path
            let process = Process()

            init(marker: String, pid: Int32) throws {
                try "#!/bin/sh\necho \"$*\" >> \(log)\n".write(toFile: tool, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool)
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", PeerWifi.helperCommand(marker: marker, pid: pid, ifconfig: tool)]
                process.standardError = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                try process.run()
            }

            deinit {
                if process.isRunning { process.terminate() }
                try? FileManager.default.removeItem(atPath: log)
                try? FileManager.default.removeItem(atPath: tool)
            }

            /// What the stand-in was asked, in order.
            var calls: [String] {
                ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            }

            /// Waits until the loop has switched AWDL off twice: it went round once and came back for more.
            func keepsItOff() async -> Bool {
                await waitUntil { calls.count >= 2 || !process.isRunning } && calls.count >= 2
            }

            /// Waits until the helper has ended.
            func ends() async -> Bool { await waitUntil { !process.isRunning } }
        }

        @Test func theHelperStopsOnceTheMarkerIsGone() async throws {
            let fixture = Fixture()
            FileManager.default.createFile(atPath: fixture.marker, contents: nil)
            let helper = try Helper(marker: fixture.marker, pid: getpid())
            #expect(await helper.keepsItOff())
            #expect(helper.process.isRunning) // the marker is there and we're alive: it keeps going
            try FileManager.default.removeItem(atPath: fixture.marker)
            #expect(await helper.ends())
            let calls = helper.calls
            #expect(calls.dropLast().allSatisfy { $0 == "awdl0 down" } && calls.last == "awdl0 up")
        }

        @Test func theHelperStopsWhenPlayFXIsGone() async throws {
            let fixture = Fixture()
            FileManager.default.createFile(atPath: fixture.marker, contents: nil)
            // A process of ours stands in for PlayFX; ending it is PlayFX quitting or crashing. (Its ID isn't given
            // to another process this soon: macOS hands IDs out in order and only reuses one after wrapping round.)
            let playFX = Process()
            playFX.executableURL = URL(fileURLWithPath: "/bin/sleep")
            playFX.arguments = ["600"]
            try playFX.run()
            defer { if playFX.isRunning { playFX.terminate() } }
            let helper = try Helper(marker: fixture.marker, pid: playFX.processIdentifier)
            #expect(await helper.keepsItOff())
            #expect(helper.process.isRunning)
            playFX.terminate()
            #expect(await waitUntil { !playFX.isRunning }) // ended and reaped: no process has its ID now
            #expect(await helper.ends()) // by itself, the marker still there
            #expect(FileManager.default.fileExists(atPath: fixture.marker))
            #expect(helper.calls.last == "awdl0 up")
        }

        @Test func bridgeReportsAndToggles() throws {
            let fixture = Fixture()
            let object = Self.object
            #expect(try object(sc_peer_wifi_status())["state"] as? String == "active")
            let paused = try object(sc_peer_wifi_set_paused(true))
            #expect(paused["state"] as? String == "paused" && paused["outcome"] as? String == "done")
            let resumed = try object(sc_peer_wifi_set_paused(false))
            #expect(resumed["state"] as? String == "active" && resumed["outcome"] as? String == "done")
            fixture.reply = (1, "User canceled. (-128)")
            #expect(try object(sc_peer_wifi_set_paused(true))["outcome"] as? String == "cancelled")
            fixture.reply = (1, "boom")
            #expect(try object(sc_peer_wifi_set_paused(true))["error"] as? String == "Couldn't pause AirDrop and Handoff: boom")
        }
        #endif
    }
}

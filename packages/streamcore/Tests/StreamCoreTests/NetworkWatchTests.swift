import Testing
@testable import StreamCore

@Suite struct NetworkWatchTests {
    typealias S = NetworkWatch.Summary

    @Test func reconnectsWhenTheMacIsOnAnotherNetworkOrBackOnline() {
        let wifi = S(online: true, primary: "en0"), ethernet = S(online: true, primary: "en7"), off = S(online: false, primary: nil)
        #expect(NetworkWatch.change(from: wifi, to: ethernet) == .changed)
        #expect(NetworkWatch.change(from: off, to: wifi) == .changed)
        #expect(NetworkWatch.change(from: wifi, to: off) == .offline)
        #expect(NetworkWatch.change(from: wifi, to: wifi) == nil) // e.g. an address renewal
        #expect(NetworkWatch.change(from: off, to: off) == nil)
    }

    @Test func eventPayload() {
        #expect(networkPayload(.changed)["online"] as? Bool == true)
        #expect(networkPayload(.offline)["online"] as? Bool == false)
        #expect(networkPayload(.changed)["type"] as? String == "network")
    }

    @Test func theFirstReportIsTheNetworkAtStartNotAChange() {
        let wifi = S(online: true, primary: "en0"), ethernet = S(online: true, primary: "en7"), off = S(online: false, primary: nil)
        var tracker = NetworkWatch.Tracker()
        #expect(tracker.report(wifi) == nil)
        #expect(tracker.report(wifi) == nil)
        #expect(tracker.report(ethernet) == .changed)
        #expect(tracker.report(off) == .offline)
        var offline = NetworkWatch.Tracker()
        #expect(offline.report(off) == nil) // started offline: nothing to reconnect yet
        #expect(offline.report(wifi) == .changed)
    }

    @Test func startsAndStops() {
        // The real monitor, on whatever network this Mac has: started, then let go (what it reports is the tracker's).
        var watch: NetworkWatch? = NetworkWatch { _ in }
        #expect(watch != nil)
        watch = nil
        _ = watch
    }
}

@Suite struct PointerTouchTests {
    typealias T = ControllerState.Touch

    @Test func mergesThePointerFingerAndPressIntoThePadState() {
        var pad = ControllerState()
        pad.buttons = ControllerButton.cross.rawValue
        pad.touches = [T(id: 3, x: 0.2, y: 0.2), T(id: 4, x: 0.8, y: 0.8)]
        let pointer = StreamSession.PointerTouch(touch: T(id: 101, x: 0.5, y: 0.5), pressed: true)
        let out = StreamSession.merged(pad, pointer)
        #expect(out.touches == [T(id: 101, x: 0.5, y: 0.5), T(id: 3, x: 0.2, y: 0.2)]) // two fingers at most
        #expect(out.buttons == ControllerButton.cross.rawValue | ControllerButton.touchpad.rawValue)
        #expect(StreamSession.merged(pad, .none) == pad) // no pointer: the pad's state as is
    }
}

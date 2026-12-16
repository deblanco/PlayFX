import Testing

@testable import PlayFXProtocol

/// The console withholding its picture (ctrl.md §6.7): PlayFX's rule over the display notices and `RP-Prohibit`.
@Suite struct WithheldPictureTests {
    func run(_ notices: [DisplayNotice], prohibited: Bool = false) -> [Bool?] {
        var state = WithheldPicture()
        return [state.connected(prohibited: prohibited)] + notices.map { state.apply($0) }
    }

    @Test func theSpecsSequenceStartsAndEndsIt() {
        // V-C11: A 01, B 00 00, B 01 ff, A 00.
        #expect(run([.a(set: true), .b(payload: [0, 0], clearsState: false), .b(payload: [1, 0xff], clearsState: true),
                     .a(set: false)]) == [nil, nil, true, false, nil])
    }

    @Test func eitherClearEndsItWhicheverComesFirst() {
        // A 00 before B 01 ff (an order the spec hasn't seen): it ends at once, not stuck until a later A 00.
        #expect(run([.a(set: true), .b(payload: [0, 0], clearsState: false), .a(set: false),
                     .b(payload: [1, 0xff], clearsState: true)]) == [nil, nil, true, false, nil])
    }

    @Test func aSetWithoutNoticeAStillCountsAndRepeatsChangeNothing() {
        #expect(run([.b(payload: [0, 0], clearsState: false), .b(payload: [2, 0], clearsState: false)]) == [nil, true, nil])
        // A lone B 01 ff (seen from a PS5 right after the session ID) and a lone A are no change.
        #expect(run([.b(payload: [1, 0xff], clearsState: true), .a(set: true), .a(set: false)]) == [nil, nil, nil, nil])
    }

    @Test func rpProhibitAtConnectStartsItAndAnAZeroEndsIt() {
        #expect(run([.a(set: false)], prohibited: true) == [true, false])
        #expect(run([.b(payload: [1, 0xff], clearsState: true)], prohibited: true) == [true, false])
        var state = WithheldPicture()
        #expect(state.connected(prohibited: false) == nil)
        #expect(!state.withheld)
    }
}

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

    @Test func notesBWithoutAChangeNothing() {
        // Seen from a PS5 when its control centre opens over a game it keeps streaming: B 01 ff, then B 00 00, no A.
        #expect(run([.b(payload: [1, 0xff], clearsState: true), .b(payload: [0, 0], clearsState: false)]) == [nil, nil, nil])
        // And after an A 00 the next B "set" needs a new A 01.
        #expect(run([.a(set: true), .a(set: false), .b(payload: [0, 0], clearsState: false)]) == [nil, nil, nil, nil])
    }

    @Test func repeatsChangeNothing() {
        #expect(run([.a(set: true), .b(payload: [0, 0], clearsState: false), .b(payload: [2, 0], clearsState: false),
                     .a(set: true)]) == [nil, nil, true, nil, nil])
        #expect(run([.a(set: false), .b(payload: [1, 0xff], clearsState: true)]) == [nil, nil, nil])
    }

    @Test func rpProhibitAtConnectStartsItAndEitherClearEndsIt() {
        #expect(run([.a(set: false)], prohibited: true) == [true, false])
        #expect(run([.b(payload: [1, 0xff], clearsState: true)], prohibited: true) == [true, false])
        var state = WithheldPicture()
        #expect(state.connected(prohibited: false) == nil)
        #expect(!state.withheld)
    }
}

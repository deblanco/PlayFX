/// Whether the console is withholding its picture: it shows something it won't stream (a video app, a protected
/// screen). Told by `RP-Prohibit: 1` when ctrl connects and by the display notices during the session (ctrl.md
/// §3.2 and §6.7). PlayFX's own rule, more forgiving than the reference client's: notice B "set" starts it whether or
/// not notice A came first, and it ends on whichever of B `01 ff` or A `00` comes first, so it can't stay stuck on
/// an order of the two the spec hasn't seen.
struct WithheldPicture: Equatable {
    private(set) var withheld = false

    /// The new state when `RP-Prohibit` changes it, else nil.
    mutating func connected(prohibited: Bool) -> Bool? { change(to: prohibited ? true : withheld) }

    /// The new state when `notice` changes it, else nil. Notice A `01` only announces; it changes nothing.
    mutating func apply(_ notice: DisplayNotice) -> Bool? {
        switch notice {
        case .a(set: true): nil
        case .a(set: false): change(to: false)
        case .b(_, let clears): change(to: !clears)
        }
    }

    private mutating func change(to value: Bool) -> Bool? {
        guard value != withheld else { return nil }
        withheld = value
        return value
    }
}

/// Whether the console is withholding its picture: it shows something it won't stream (a video app, a protected
/// screen). Told by `RP-Prohibit: 1` when ctrl connects and by the display notices during the session (ctrl.md
/// §3.2 and §6.7). It starts as the reference client's does: notice B "set" counts only after notice A `01`, since a
/// PS5 sends B `01 ff` then B `00 00` without A when its control centre opens over a picture it keeps streaming
/// (ctrl.md, "Observed on a real console: display notices"). It ends more readily than the reference's: on
/// whichever of B `01 ff` or A `00` comes first, so it can't stay up on an order of the two the spec hasn't seen.
struct WithheldPicture: Equatable {
    private(set) var withheld = false
    /// Notice A `01` came, and no A `00` since: a notice B "set" now starts it.
    private var announced = false

    /// The new state when `RP-Prohibit` changes it, else nil.
    mutating func connected(prohibited: Bool) -> Bool? { change(to: prohibited ? true : withheld) }

    /// The new state when `notice` changes it, else nil.
    mutating func apply(_ notice: DisplayNotice) -> Bool? {
        switch notice {
        case .a(set: true):
            announced = true
            return nil
        case .a(set: false):
            announced = false
            return change(to: false)
        case .b(_, clearsState: true):
            return change(to: false)
        case .b(_, clearsState: false):
            return announced ? change(to: true) : nil
        }
    }

    private mutating func change(to value: Bool) -> Bool? {
        guard value != withheld else { return nil }
        withheld = value
        return value
    }
}

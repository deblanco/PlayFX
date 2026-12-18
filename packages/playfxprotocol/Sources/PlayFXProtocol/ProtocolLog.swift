/// Problems no error or event carries to the app: what the console sent that doesn't parse, and states that
/// shouldn't happen. They go to the app's sink (StreamCore's log, at error level); with none set they're dropped.
/// A problem that could repeat per packet or message is reported once per session, by the code that finds it.
public enum ProtocolLog {
    public typealias Sink = @Sendable (String) -> Void

    private static let lock = UnfairLock()
    nonisolated(unsafe) private static var sink: Sink?

    /// Where problems go from now on; nil drops them.
    public static func setSink(_ sink: Sink?) { lock.withLock { self.sink = sink } }

    static func error(_ message: @autoclosure () -> String) {
        guard let sink = lock.withLock({ self.sink }) else { return }
        sink(message())
    }
}

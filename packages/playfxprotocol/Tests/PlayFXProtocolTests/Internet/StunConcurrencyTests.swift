import Foundation
import Testing

@testable import PlayFXProtocol
@testable import PlayFXProtocolTestSupport

/// STUN asked of all servers at once (a client choice, DESIGN.md): the same socket, the spec's server order, one 5 s wait
/// for all instead of one each.
@Suite(.serialized) struct StunConcurrencyTests {
    /// A STUN server on loopback with a delay and a port shift; `nil` delay never answers. Records who asked.
    final class Server: @unchecked Sendable {
        let socket: LoopbackGuardedPunchSocket
        let askedFrom = Locked<[UInt16]>([])
        let firstRequestAt = Locked<Double?>(nil)
        private let stopped = Locked(false)

        init(delay: Double?, shift: Int = 0, onFirstRequest: (@Sendable () -> Void)? = nil) throws {
            socket = try loopbackSocket()
            Thread { [self] in
                while !stopped.with({ $0 }) {
                    guard let packet = try? socket.receive(timeout: 0.02), packet.bytes.count == 20 else { continue }
                    if firstRequestAt.with({ let first = $0 == nil; if first { $0 = monotonicSeconds() }; return first }) {
                        onFirstRequest?()
                    }
                    askedFrom.with { $0.append(packet.port) }
                    guard let delay else { continue }
                    let reply = Self.reply(to: packet, shift: shift)
                    let socket = socket
                    Thread {
                        sleepSeconds(delay)
                        try? socket.send(reply, to: packet.host, port: packet.port)
                    }.start()
                }
            }.start()
        }

        static func reply(to packet: UDPPacket, shift: Int) -> [UInt8] {
            let cookie = StunClient.cookie
            let port = UInt16(truncatingIfNeeded: Int(packet.port) + shift) ^ 0x2112
            let address = zip(packet.host.split(separator: ".").compactMap { UInt8($0) }, cookie).map { $0 ^ $1 }
            let attribute: [UInt8] = [0x00, 0x20, 0x00, 0x08, 0x00, 0x01, UInt8(port >> 8), UInt8(port & 0xff)] + address
            return [0x01, 0x01, 0x00, UInt8(attribute.count)] + cookie + Array(packet.bytes[8..<20]) + attribute
        }

        var entry: StunServer { StunServer(host: "127.0.0.1", port: socket.localPort) }
        func stop() { stopped.with { $0 = true } }
    }

    /// A clock that only moves when the test moves it: the staggering and the timeouts follow it, not the machine's load.
    final class SteppedClock: Sendable {
        private let seconds = Locked(0.0)
        func set(_ value: Double) { seconds.with { $0 = value } }
        var read: @Sendable () -> Double { { [seconds] in seconds.with { $0 } } }
    }

    static func environment(timeout: Double, cancelled: @escaping @Sendable () -> Bool = { false },
                            log: @escaping @Sendable (String) -> Void = { _ in },
                            clock: (@Sendable () -> Double)? = nil) -> StunEnvironment {
        StunEnvironment(resolve: { $0 == "gone.example" ? nil : "127.0.0.1" }, timeout: timeout, isCancelled: cancelled, log: log,
                        clock: clock)
    }

    /// Runs `collectConcurrently` on a thread of its own; the result appears in the box when it returns.
    static func collecting(socket: any UDPPunchSocket, servers: [Server], wanted: Int, environment: StunEnvironment)
        -> Locked<[StunAnswer]?> {
        let result = Locked<[StunAnswer]?>(nil)
        let entries = servers.map(\.entry)
        Thread {
            let answers = StunClient.collectConcurrently(socket: socket, servers: entries, wanted: wanted, environment: environment)
            result.with { $0 = answers }
        }.start()
        return result
    }

    static func asked(_ server: Server) -> Bool { !server.askedFrom.with { $0.isEmpty } }

    @Test func serversThatNeverAnswerCostOneTimeoutNotOneEach() throws {
        let silent = try (0..<4).map { _ in try Server(delay: nil) }
        defer { silent.forEach { $0.stop() } }
        let socket = try loopbackSocket()
        defer { socket.close() }
        let lines = Locked<[String]>([])
        let clock = SteppedClock()
        let result = Self.collecting(
            socket: socket, servers: silent, wanted: 4,
            environment: Self.environment(timeout: 0.5, log: { line in lines.with { $0.append(line) } }, clock: clock.read))
        // Server 0 is asked at once (so the start time is read: 0 s); the last one 0.3 s in.
        #expect(eventually(10) { Self.asked(silent[0]) })
        clock.set(0.31)
        #expect(eventually(10) { silent.allSatisfy(Self.asked) })
        // No server has had its 0.5 s yet: still waiting.
        #expect(result.with { $0 } == nil)
        // 0.81 s in, the last server has had its 0.5 s: done, with one wait for all (one after the other would be 2 s).
        clock.set(0.81)
        #expect(eventually(10) { result.with { $0 } != nil })
        #expect(result.with { $0 }?.isEmpty == true)
        #expect(lines.with { $0 }.filter { $0.contains(": no answer in 0 s") }.count == 4)
        #expect(lines.with { $0 }.last == "STUN: 0 answer(s) of 4 wanted from 4 server(s) in 0.8 s")
    }

    @Test func answersKeepTheServerOrderNotTheArrivalOrder() throws {
        // Server 0 answers last, server 1 first, server 2 in between.
        let servers = try [Server(delay: 0.3, shift: 1), Server(delay: 0, shift: 2), Server(delay: 0.1, shift: 3)]
        defer { servers.forEach { $0.stop() } }
        let socket = try loopbackSocket()
        defer { socket.close() }
        let answers = StunClient.collectConcurrently(
            socket: socket, servers: servers.map(\.entry), wanted: 3, environment: Self.environment(timeout: 2))
        #expect(answers.map(\.port) == [1, 2, 3].map { socket.localPort &+ UInt16($0) })
        // And it is the order the prediction sees: a step of 1 each.
        #expect(NATPrediction.predict(answers)?.increment == 1)
    }

    @Test func itStopsAsSoonAsEnoughHaveAnswered() throws {
        let servers = try [Server(delay: 0), Server(delay: 0.05, shift: 1), Server(delay: nil), Server(delay: nil)]
        defer { servers.forEach { $0.stop() } }
        let socket = try loopbackSocket()
        defer { socket.close() }
        let clock = SteppedClock()
        let result = Self.collecting(socket: socket, servers: servers, wanted: 2,
                                     environment: Self.environment(timeout: 5, clock: clock.read))
        #expect(eventually(10) { Self.asked(servers[0]) })
        // Server 1's turn; the clock stays there, so servers 2 and 3 never come up and no timeout can end it.
        clock.set(0.11)
        #expect(eventually(10) { result.with { $0 } != nil })
        #expect(result.with { $0 }?.count == 2)
        #expect(!Self.asked(servers[2]) && !Self.asked(servers[3]))
        // One answer wanted (the data hole): done with the first.
        let one = StunClient.collectConcurrently(
            socket: socket, servers: servers.map(\.entry), wanted: 1, environment: Self.environment(timeout: 5))
        #expect(one.count == 1)
    }

    @Test func everyRequestComesFromTheHolesOwnSocket() throws {
        let servers = try (0..<4).map { _ in try Server(delay: 0) }
        defer { servers.forEach { $0.stop() } }
        let socket = try loopbackSocket()
        defer { socket.close() }
        _ = StunClient.collectConcurrently(
            socket: socket, servers: servers.map(\.entry), wanted: 4, environment: Self.environment(timeout: 2))
        for server in servers { #expect(server.askedFrom.with { $0 } == [socket.localPort]) }
    }

    /// An early stop leaves no worker acting afterwards: not a send, not a log line, not even a request to the servers it
    /// hadn't reached yet. Repeated with the socket closed as soon as the call returns (the way a caller drops it).
    @Test func anEarlyStopLeavesNoWorkerBehind() throws {
        // Server 0 answers at once; the five others would be asked 0.1 s to 0.5 s in.
        let servers = try [Server(delay: 0)] + (0..<5).map { _ in try Server(delay: nil) }
        defer { servers.forEach { $0.stop() } }
        struct Run {
            var socket: LoopbackGuardedPunchSocket
            var lines: Locked<[String]>
            var sentAtReturn: Int
            var loggedAtReturn: Int
        }
        var runs: [Run] = []
        // The clock stays at 0 until every call has returned: only server 0 has had its turn when the answer stops it.
        let clock = SteppedClock()
        for _ in 0..<40 {
            let socket = try loopbackSocket()
            let lines = Locked<[String]>([])
            let answers = StunClient.collectConcurrently(
                socket: socket, servers: servers.map(\.entry), wanted: 1,
                environment: Self.environment(timeout: 5, log: { line in lines.with { $0.append(line) } }, clock: clock.read))
            #expect(answers.count == 1)
            runs.append(Run(socket: socket, lines: lines, sentAtReturn: socket.destinations.with { $0.count },
                            loggedAtReturn: lines.with { $0.count }))
            socket.close()  // gone as soon as the call returns
        }
        // Now every staggered server's turn has come: a worker still waiting would act. Nothing more was sent or logged by
        // any of the calls (given time to do the wrong thing).
        clock.set(10)
        sleepSeconds(0.8)
        for run in runs {
            #expect(run.socket.destinations.with { $0.count } == run.sentAtReturn)
            #expect(run.lines.with { $0.count } == run.loggedAtReturn)
        }
        for server in servers.dropFirst() { #expect(server.askedFrom.with { $0.isEmpty }, "a server behind the stop was asked") }
        #expect(servers[0].askedFrom.with { $0.count } == 40)
    }

    @Test func aServerThatDoesNotResolveDoesNotHoldTheOthersBack() throws {
        let good = try [Server(delay: 0), Server(delay: 0, shift: 1)]
        defer { good.forEach { $0.stop() } }
        let socket = try loopbackSocket()
        defer { socket.close() }
        let lines = Locked<[String]>([])
        let servers = [StunServer(host: "gone.example", port: 3478)] + good.map(\.entry)
        let answers = StunClient.collectConcurrently(
            socket: socket, servers: servers, wanted: 4,
            environment: Self.environment(timeout: 0.5, log: { line in lines.with { $0.append(line) } }))
        #expect(answers.map(\.port) == [socket.localPort, socket.localPort &+ 1])
        #expect(lines.with { $0 }.contains("STUN gone.example:3478: did not resolve"))
    }

    @Test func cancellingEndsItAtOnce() throws {
        let silent = try (0..<3).map { _ in try Server(delay: nil) }
        defer { silent.forEach { $0.stop() } }
        let socket = try loopbackSocket()
        defer { socket.close() }
        let cancelled = Locked(false)
        // The clock never moves: no turn after server 0's and no timeout, so only the cancel can end it.
        let clock = SteppedClock()
        let result = Self.collecting(
            socket: socket, servers: silent, wanted: 4,
            environment: Self.environment(timeout: 30, cancelled: { cancelled.with { $0 } }, clock: clock.read))
        #expect(eventually(10) { Self.asked(silent[0]) })
        cancelled.with { $0 = true }
        #expect(eventually(10) { result.with { $0 } != nil })
        #expect(result.with { $0 }?.isEmpty == true)
        #expect(!Self.asked(silent[1]) && !Self.asked(silent[2]))
    }
}

/// The start command goes out while STUN runs (a client choice, DESIGN.md); every failure still gives everything back.
extension StreamSessionSuites {
    @Suite struct EarlyStartTests {
        static let commandPath = "/api/cloudAssistedNavigation/v2/users/me/commands"

        /// A PSN request list that includes the start command.
        static func commandSent(_ rig: InternetRig) -> Bool { !rig.psn.requests(containing: commandPath).isEmpty }

        @Test func theStartCommandGoesOutBeforeStunFinishes() async throws {
            let rig = try InternetRig()
            defer { rig.stop() }
            rig.mapper.failsMapping = true
            // Server 3 is asked 0.3 s in on STUN's clock, which is held at 0.25 s until the start command is out: STUN
            // can't get there before the command, nor finish (it wants a fourth answer), unless the two run side by
            // side. A start that waits for STUN would wait for ever: the test then lets the clock go and fails.
            let seen = Locked<Bool?>(nil)
            let spy = try StunConcurrencyTests.Server(delay: nil) { seen.with { $0 = Self.commandSent(rig) } }
            defer { spy.stop() }
            let real = rig.stun.socket.localPort
            let real1 = StunServer(host: "127.0.0.1", port: real)
            rig.environment.stunServers = { [real1, real1, real1, spy.entry, real1] }
            let base = monotonicSeconds()
            let clockLetGo = Locked(false)
            rig.environment.stun.clock = {
                let elapsed = monotonicSeconds() - base
                return Self.commandSent(rig) || clockLetGo.with({ $0 }) ? elapsed : min(elapsed, 0.25)
            }
            let starting = Task { try await rig.start() }
            if !(await waitUntil(timeout: 120) { Self.commandSent(rig) }) {
                Issue.record("the start command waited for STUN")
                clockLetGo.with { $0 = true }
            }
            let session = try await starting.value
            defer { session.stop() }
            #expect(await waitUntil { seen.with { $0 } != nil })
            #expect(seen.with { $0 } == true, "the start command was sent before STUN's fourth server was asked")
            // The console's OFFER was answered and ours went out after the command and after STUN.
            let kinds = rig.psn.requests.map { $0.url.path }
            let command = try #require(kinds.firstIndex(of: Self.commandPath))
            let offer = try #require(rig.psn.requests.firstIndex { $0.url.path.hasSuffix("/sessionMessage") && $0.bodyText.contains("OFFER") })
            #expect(command < offer)
            #expect(rig.stages.with { $0 }.prefix(3) == [.linkingPSN, .wakingConsole, .ctrlHole])
        }

        @Test func aRefusedStartCommandCutsStunShortAndGivesEverythingBack() async throws {
            let rig = try InternetRig { $0.startStatus = 500 }
            defer { rig.stop() }
            rig.mapper.failsMapping = true
            let silent = try (0..<4).map { _ in try StunConcurrencyTests.Server(delay: nil) }
            defer { silent.forEach { $0.stop() } }
            rig.environment.stunServers = { silent.map(\.entry) }
            // STUN's clock stands still: it can't run out, so only the refused command can end it.
            rig.environment.stun = StunEnvironment(resolve: { $0 }, timeout: 30, clock: { 0 })
            let ended = Locked(false)
            let task = Task {
                let error = await rig.startFailure()
                ended.with { $0 = true }
                return error
            }
            guard await waitUntil(timeout: 60, { ended.with { $0 } }) else {
                Issue.record("STUN was waited out: the refused command didn't cut it short")
                return
            }
            #expect(await task.value == .psn(.httpStatus(step: .startCommand, status: 500)))
            await rig.expectGivenBack()
            #expect(rig.mapper.mapped.with { $0.count } == 1)
        }

        @Test func noCandidatesWhileTheConsoleBootsLeavesPSN() async throws {
            let rig = try InternetRig()
            defer { rig.stop() }
            rig.mapper.failsMapping = true
            rig.environment.stunServers = { [] }
            // The command may or may not have gone out before the candidates failed; either way the session is left.
            #expect(await rig.startFailure() == .noPublicAddress)
            await rig.expectGivenBack()
        }

        @Test func cancellingDuringStunGivesEverythingBack() async throws {
            let rig = try InternetRig()
            defer { rig.stop() }
            rig.mapper.failsMapping = true
            let silent = try (0..<4).map { _ in try StunConcurrencyTests.Server(delay: nil) }
            defer { silent.forEach { $0.stop() } }
            rig.environment.stunServers = { silent.map(\.entry) }
            // STUN's clock stands still: it can't run out, so only the cancel can end it.
            rig.environment.stun = StunEnvironment(resolve: { $0 }, timeout: 30, clock: { 0 })
            let ended = Locked(false)
            let task = Task {
                let error = await rig.startFailure()
                ended.with { $0 = true }
                return error
            }
            #expect(await waitUntil { silent.contains { $0.firstRequestAt.with { $0 } != nil } })
            task.cancel()
            guard await waitUntil(timeout: 60, { ended.with { $0 } }) else {
                Issue.record("the cancel didn't end STUN")
                return
            }
            #expect(await task.value == .cancelled)
            await rig.expectGivenBack()
        }
    }
}

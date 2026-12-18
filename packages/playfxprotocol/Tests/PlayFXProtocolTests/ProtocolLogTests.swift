import Foundation
import Testing

@testable import PlayFXProtocol
@testable import PlayFXProtocolTestSupport

/// Every `ProtocolLog` line of the test run. One sink for the whole process: suites run in parallel, so a test looks
/// for its own lines instead of setting and clearing the sink.
final class ProtocolLogCapture: Sendable {
    static let shared = ProtocolLogCapture()
    private let lines = Locked<[String]>([])

    private init() {
        let lines = lines
        ProtocolLog.setSink { line in lines.with { $0.append(line) } }
    }

    func count(_ text: String) -> Int { lines.with { $0.filter { $0.contains(text) }.count } }
}

@Suite struct ProtocolLogTests {
    @Test func malformedMeansAKnownTypeWhosePayloadDoesNotFit() {
        #expect(CtrlInbound.isMalformed(type: CtrlType.displayNoticeA, payload: []))
        #expect(!CtrlInbound.isMalformed(type: CtrlType.displayNoticeA, payload: [2]))  // ignored by the spec
        #expect(CtrlInbound.isMalformed(type: CtrlType.displayNoticeB, payload: [1]))
        #expect(CtrlInbound.isMalformed(type: CtrlType.loginResult, payload: [1, 2]))
        #expect(CtrlInbound.isMalformed(type: CtrlType.keyboardOpened, payload: [1]))
        #expect(CtrlInbound.isMalformed(type: CtrlType.keyboardTextChanged, payload: [1]))
        #expect(!CtrlInbound.isMalformed(type: 0x7777, payload: [1]))
        #expect(!CtrlInbound.isMalformed(type: CtrlType.switchToStreamAck, payload: []))
    }

    @Test func anUnusableHelloReplyIsOneThatDoesNotParseNotARefusal() {
        let unusable: [StreamHandshakeError] = [
            .malformed(.truncated), .missingPublicKey, .publicKeyTooLong, .missingSignature, .signatureTooLong,
            .invalidPublicKey, .ecdhFailed, .badHandshakeKey,
        ]
        for error in unusable { #expect(StreamLink.isUnusableReply(error)) }
        for error: StreamHandshakeError in [.versionRejected, .keyRejected, .consoleSignatureMismatch, .finished] {
            #expect(!StreamLink.isUnusableReply(error))
        }
        #expect(!StreamLink.isUnusableReply(FailureKind.timeout))
    }
}

extension SessionLoopbackTests {
    @Test func aMalformedKnownCtrlMessageIsLoggedOnceAndStillDelivered() async throws {
        let capture = ProtocolLogCapture.shared
        let console = Self.console { peer in
            peer.send(0x05, [7, 7, 7])
            peer.send(0x05, [7, 7, 7])
            peer.send(0x01, [2])  // a notice A value the spec ignores: not malformed
            peer.send(0x01, [1])
            peer.pump()
        }
        defer { console.stop() }
        let log = EventLog()
        let session = try await Self.start(console, log: log)
        #expect(await log.wait { $0.contains(.displayNotice(.a(set: true))) })
        #expect(log.all.filter { $0 == .notice(type: 0x05, payload: [7, 7, 7]) }.count == 2)
        #expect(capture.count("type 0x0005 doesn't fit its layout (3 bytes)") == 1)
        #expect(capture.count("type 0x0001") == 0)
        session.stop()
        _ = await log.waitForEnd()
    }

    @Test func aCtrlEndOnAProtocolFaultIsLogged() async throws {
        let capture = ProtocolLogCapture.shared
        let console = Self.console { peer in peer.write(hex("00300000 0099 0000") + [1, 2, 3]); peer.pump() }
        defer { console.stop() }
        let log = EventLog()
        _ = try await Self.start(console, log: log)
        #expect(await log.waitForEnd() == .frameTooLarge(length: 0x300000))
        #expect(capture.count("ctrl ended: frame of 3145728 bytes is too large") == 1)
    }

    @Test func aCtrlEndTheConsoleChoseIsNotLogged() async throws {
        let capture = ProtocolLogCapture.shared
        let console = Self.console { peer in
            peer.finish()
            peer.waitForClose()
        }
        defer { console.stop() }
        let log = EventLog()
        _ = try await Self.start(console, log: log)
        #expect(await log.waitForEnd() == .consoleClosed)
        #expect(capture.count("ctrl ended: console closed") == 0)
    }
}

extension StreamSessionSuites {
    @Suite struct ProtocolLogSessionTests {
        @Test func aStreamMessageThatDoesNotParseIsLoggedOncePerSession() async throws {
            let capture = ProtocolLogCapture.shared
            let console = try StreamConsole()
            defer { console.stop() }
            let recorder = EventRecorder()
            let session = try await startSession(console, recorder: recorder)
            defer { session.stop() }
            // Field 1 says 32 bytes follow; 5 do.
            console.send(hex("0a 20 01 02 03 04 05"))
            console.send(hex("0a 20 01 02 03 04 05"))
            console.send(hex("08 10 8a 01 03 08 e8 07"))  // ConnectionQuality, which still arrives
            #expect(await recorder.wait { $0.contains(.quality) })
            #expect(capture.count("stream: a message from the console doesn't parse (7 bytes") == 1)
        }

        @Test func anUnusableHelloReplyIsLoggedAndARefusalIsNot() async throws {
            let capture = ProtocolLogCapture.shared
            for script in [ReplyScript.noKey, .versionRejected] {
                let console = try StreamConsole()
                console.replyScript = script
                defer { console.stop() }
                _ = try #require(await startFailure(console))
            }
            #expect(capture.count("HelloReply is unusable (missingPublicKey)") >= 1)
            #expect(capture.count("versionRejected") == 0)
        }

        @Test func anAudioHeaderOfTheWrongSizeIsLogged() async throws {
            let capture = ProtocolLogCapture.shared
            let console = try StreamConsole()
            console.infoScript = .badAudio
            defer { console.stop() }
            _ = try #require(await startFailure(console))
            #expect(capture.count("stream handshake: the console's audio header is") >= 1)
        }

        @Test func aSessionInitAnswerThatDoesNotParseIsLoggedAndARefusalIsNot() async throws {
            let capture = ProtocolLogCapture.shared
            let garbage = try StreamConsole(initReplies: { _ in .raw(Array("garbage\r\n\r\n".utf8)) })
            defer { garbage.stop() }
            #expect(await startFailure(garbage) == .session(.invalidResponse, stage: .sessionInit))
            #expect(capture.count("session init failed: invalidResponse") >= 1)

            let busy = try StreamConsole(initReplies: { _ in .refuse(reason: "80108b10") })
            defer { busy.stop() }
            #expect(await startFailure(busy) == .session(.consoleBusy, stage: .sessionInit))
            #expect(capture.count("consoleBusy") == 0)
        }
    }
}

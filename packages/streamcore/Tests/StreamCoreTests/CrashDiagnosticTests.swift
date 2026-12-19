import Darwin
import Foundation
import Testing
@testable import StreamCore

/// The App Store edition's MetricKit inbox: the files the desktop app's reports.rs reads.
@Suite struct CrashDiagnosticInboxTests {
    /// A fresh folder per test, removed afterwards.
    final class Folder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("playfx-mx-\(UUID().uuidString)")
        init() { _ = CrashDiagnosticInbox.makeFolder(url) }
        deinit { try? FileManager.default.removeItem(at: url) }
        var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }
    }

    static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    static let begin = date("2026-12-18T10:00:00Z")
    static let end = date("2026-12-18T10:05:00Z")
    static let diagnostic = Data(#"{"a":1}"#.utf8) // SHA-256 015abd7f5cc5…
    static let name = "mx-20261218T100500-015abd7f5cc5.json"

    static func contents(_ url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func namesTheFileByEndAndDigest() {
        #expect(CrashDiagnosticInbox.fileName(diagnostic: Self.diagnostic, end: Self.end) == Self.name)
        // UTC whatever the zone, 24-hour clock, and only [A-Za-z0-9-] before ".json".
        let late = Self.date("2026-01-02T23:59:58Z")
        let name = CrashDiagnosticInbox.fileName(diagnostic: Data("{}".utf8), end: late)
        #expect(name.hasPrefix("mx-20260102T235958-") && name.hasSuffix(".json"))
        let stem = name.dropLast(".json".count)
        #expect(stem.count == "mx-20260102T235958-".count + 12)
        #expect(stem.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        #expect(stem.suffix(12).allSatisfy { "0123456789abcdef".contains($0) })
        #expect(CrashDiagnosticInbox.timestamp(Self.end) == "2026-12-18T10:05:00Z")
    }

    @Test func writesTheDiagnosticAsAnObject() throws {
        let folder = Folder()
        let file = try #require(try CrashDiagnosticInbox.write(diagnostic: Self.diagnostic, begin: Self.begin,
                                                                end: Self.end, to: folder.url))
        #expect(file.lastPathComponent == Self.name)
        #expect(folder.names == [Self.name])
        let content = try Self.contents(file)
        #expect(content["format"] as? Int == 1)
        #expect(content["timeStampBegin"] as? String == "2026-12-18T10:00:00Z")
        #expect(content["timeStampEnd"] as? String == "2026-12-18T10:05:00Z")
        #expect(content["diagnostic"] as? NSDictionary == ["a": 1] as NSDictionary)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func writesAPartialFileThenRenamesIt() throws {
        let folder = Folder()
        var seen: [String] = []
        var partialName = ""
        // A leftover from a write cut short is replaced, not appended to.
        try Data("half".utf8).write(to: folder.url.appendingPathComponent(Self.name + ".partial"))
        let file = try CrashDiagnosticInbox.write(diagnostic: Self.diagnostic, begin: Self.begin, end: Self.end,
                                                  to: folder.url) { partial in
            partialName = partial.lastPathComponent
            seen = folder.names
        }
        #expect(partialName == Self.name + ".partial")
        #expect(seen == [Self.name + ".partial"]) // the final name appears only once it's whole
        #expect(folder.names == [Self.name])
        #expect(try Self.contents(try #require(file))["format"] as? Int == 1)
    }

    @Test func neverOverwritesAFile() throws {
        let folder = Folder()
        let first = try CrashDiagnosticInbox.write(diagnostic: Self.diagnostic, begin: Self.begin, end: Self.end, to: folder.url)
        #expect(first != nil)
        let before = try Data(contentsOf: try #require(first))
        // The same diagnostic again (MetricKit delivered it twice): nothing new, nothing replaced.
        #expect(try CrashDiagnosticInbox.write(diagnostic: Self.diagnostic, begin: Self.end, end: Self.end,
                                               to: folder.url) == nil)
        #expect(try Data(contentsOf: try #require(first)) == before)
        #expect(folder.names == [Self.name])
    }

    @Test func aFileThatAppearsMeanwhileIsKept() throws {
        let folder = Folder()
        let file = folder.url.appendingPathComponent(Self.name)
        let result = try CrashDiagnosticInbox.write(diagnostic: Self.diagnostic, begin: Self.begin, end: Self.end,
                                                    to: folder.url) { _ in
            FileManager.default.createFile(atPath: file.path, contents: Data("theirs".utf8))
        }
        #expect(result == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "theirs")
        #expect(folder.names == [Self.name]) // the partial file is gone too
    }

    @Test func rejectsWhatIsNotAJSONObject() {
        let folder = Folder()
        for bad in ["not json", "[1,2]", "\"text\"", ""] {
            #expect(throws: CrashDiagnosticInbox.WriteError.notAnObject) {
                try CrashDiagnosticInbox.write(diagnostic: Data(bad.utf8), begin: Self.begin, end: Self.end, to: folder.url)
            }
        }
        #expect(folder.names.isEmpty)
    }

    @Test func aMissingOrBadFolderFails() throws {
        let folder = Folder()
        let missing = folder.url.appendingPathComponent("missing")
        #expect(throws: CrashDiagnosticInbox.WriteError.io(ENOENT)) {
            try CrashDiagnosticInbox.write(diagnostic: Self.diagnostic, begin: Self.begin, end: Self.end, to: missing)
        }
        let plainFile = folder.url.appendingPathComponent("file")
        FileManager.default.createFile(atPath: plainFile.path, contents: nil)
        #expect(throws: CrashDiagnosticInbox.WriteError.io(ENOTDIR)) {
            try CrashDiagnosticInbox.write(diagnostic: Self.diagnostic, begin: Self.begin, end: Self.end, to: plainFile)
        }
        #expect(!CrashDiagnosticInbox.makeFolder(plainFile))
        #expect(!CrashDiagnosticInbox.makeFolder(plainFile.appendingPathComponent("below")))
    }

    @Test func makesThePrivateFolderAndItsParents() throws {
        let folder = Folder()
        let inbox = folder.url.appendingPathComponent("reports/metrickit")
        #expect(CrashDiagnosticInbox.makeFolder(inbox))
        #expect(CrashDiagnosticInbox.makeFolder(inbox)) // already there
        for path in [inbox.path, inbox.deletingLastPathComponent().path] {
            let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
            #expect(mode == 0o700)
        }
    }

    @Test func receivesEveryCrashOfEveryPayload() throws {
        let folder = Folder()
        let other = Data(#"{"callStackTree":{"callStacks":[]},"diagnosticMetaData":{"signal":11}}"#.utf8)
        let next = Self.date("2026-12-19T09:00:00Z")
        let written = CrashDiagnosticInbox.receive([
            .init(diagnostics: [Self.diagnostic, Data("bad".utf8), other], begin: Self.begin, end: Self.end),
            .init(diagnostics: [], begin: Self.end, end: next),
            .init(diagnostics: [Self.diagnostic], begin: Self.end, end: Self.end), // delivered again
            .init(diagnostics: [Self.diagnostic], begin: Self.end, end: next), // a later payload: its own file
        ], to: folder.url)
        #expect(written.map(\.lastPathComponent) == [
            Self.name, CrashDiagnosticInbox.fileName(diagnostic: other, end: Self.end),
            "mx-20261219T090000-015abd7f5cc5.json",
        ])
        #expect(folder.names == written.map(\.lastPathComponent).sorted())
        let signal = try Self.contents(written[1])["diagnostic"] as? [String: Any]
        #expect((signal?["diagnosticMetaData"] as? [String: Any])?["signal"] as? Int == 11)
        #expect(CrashDiagnosticInbox.receive([.init(diagnostics: [Self.diagnostic], begin: Self.begin, end: Self.end)],
                                             to: folder.url.appendingPathComponent("missing")).isEmpty)
    }
}

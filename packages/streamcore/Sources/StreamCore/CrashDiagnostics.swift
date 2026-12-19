import CryptoKit
import Darwin
import Foundation
import os
#if canImport(MetricKit)
import MetricKit
#endif

/// The App Store edition's crash reports. The sandbox hides ~/Library/Logs/DiagnosticReports, so macOS's own
/// crash diagnostics come through MetricKit instead, at the next launch. Each one is written as a file in an inbox
/// folder the host names; the host (reports.rs) reads the files into its pending-crash flow and deletes them.
///
/// A file is `mx-<yyyyMMdd'T'HHmmss of the payload's end, UTC>-<first 12 hex of SHA-256 of the diagnostic>.json`:
/// `{"format":1,"timeStampBegin":"<ISO 8601 UTC>","timeStampEnd":"…","diagnostic":{…the diagnostic's JSON…}}`.
/// It is written as `<name>.partial` and then renamed, and an existing file is never replaced.
public enum CrashDiagnosticInbox {
    /// One delivered payload: its crash diagnostics' JSON and the period it covers.
    struct Payload {
        var diagnostics: [Data]
        var begin: Date
        var end: Date
    }

    enum WriteError: Error, Equatable {
        /// The diagnostic isn't a JSON object.
        case notAnObject
        /// The file couldn't be written or renamed (errno).
        case io(Int32)
    }

    /// The version of the file's layout.
    static let format = 1

    /// Creates the folder (and any missing parent) with mode 0700. False if it can't, or the path is a file.
    static func makeFolder(_ dir: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// `mx-20261218T100500-0123456789ab.json`.
    static func fileName(diagnostic: Data, end: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        let digest = SHA256.hash(data: diagnostic).map { String(format: "%02x", $0) }.joined()
        return "mx-\(formatter.string(from: end))-\(digest.prefix(12)).json"
    }

    /// `2026-12-18T10:05:00Z`.
    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Writes one diagnostic into `dir`. Returns the new file, or nil when that diagnostic's file is there already.
    /// `beforeRename` runs between writing the `.partial` file and renaming it (tests).
    @discardableResult
    static func write(diagnostic: Data, begin: Date, end: Date, to dir: URL,
                      beforeRename: (URL) -> Void = { _ in }) throws -> URL? {
        guard let object = try? JSONSerialization.jsonObject(with: diagnostic), object is [String: Any] else {
            throw WriteError.notAnObject
        }
        let file = dir.appendingPathComponent(fileName(diagnostic: diagnostic, end: end))
        if FileManager.default.fileExists(atPath: file.path) { return nil }
        let content: [String: Any] = [
            "format": format, "timeStampBegin": timestamp(begin), "timeStampEnd": timestamp(end), "diagnostic": object,
        ]
        let data = try JSONSerialization.data(withJSONObject: content, options: [.sortedKeys])
        let partial = dir.appendingPathComponent(file.lastPathComponent + ".partial")
        // A leftover from a write cut short is replaced; a link isn't followed.
        let fd = open(partial.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw WriteError.io(errno) }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        let closed = close(fd) == 0
        guard written == data.count, closed else {
            unlink(partial.path)
            throw WriteError.io(EIO)
        }
        beforeRename(partial)
        // RENAME_EXCL: never replaces a file that appeared meanwhile.
        guard renamex_np(partial.path, file.path, UInt32(RENAME_EXCL)) == 0 else {
            let error = errno
            unlink(partial.path)
            if error == EEXIST { return nil }
            throw WriteError.io(error)
        }
        return file
    }

    /// Writes every crash diagnostic of the payloads into `dir`; returns the new files. A failure is logged as a
    /// warning (an error-level entry would queue itself as a report) and the rest still go in.
    @discardableResult
    static func receive(_ payloads: [Payload], to dir: URL) -> [URL] {
        var written: [URL] = []
        for payload in payloads {
            for diagnostic in payload.diagnostics {
                do {
                    if let file = try write(diagnostic: diagnostic, begin: payload.begin, end: payload.end, to: dir) {
                        written.append(file)
                    }
                } catch {
                    Log.warning(.session, "Couldn't keep a crash diagnostic from macOS: \(error)")
                }
            }
        }
        return written
    }
}

#if canImport(MetricKit) && os(macOS)
/// Receives MetricKit's diagnostic payloads (once a day, or at the next launch after a crash) and hands their crash
/// diagnostics to the inbox. A thin adapter: the inbox does the work.
final class CrashDiagnosticSubscriber: NSObject, MXMetricManagerSubscriber {
    let dir: URL

    init(dir: URL) { self.dir = dir }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        CrashDiagnosticInbox.receive(payloads.map { payload in
            CrashDiagnosticInbox.Payload(diagnostics: (payload.crashDiagnostics ?? []).map { $0.jsonRepresentation() },
                                         begin: payload.timeStampBegin, end: payload.timeStampEnd)
        }, to: dir)
    }
}

/// The one subscription a process makes.
enum CrashDiagnostics {
    private static let subscriber = OSAllocatedUnfairLock<CrashDiagnosticSubscriber?>(uncheckedState: nil)

    /// The inbox folder of the subscription, nil before the first start (tests).
    static var folder: URL? { subscriber.withLockUnchecked { $0?.dir } }

    /// Creates `dir` (0700) and subscribes to MetricKit, once: a later call only makes sure its folder exists.
    /// False when the folder can't be created.
    static func start(dir: URL) -> Bool {
        guard CrashDiagnosticInbox.makeFolder(dir) else { return false }
        subscriber.withLockUnchecked { current in
            guard current == nil else { return }
            let subscriber = CrashDiagnosticSubscriber(dir: dir)
            MXMetricManager.shared.add(subscriber)
            current = subscriber
        }
        return true
    }
}
#endif

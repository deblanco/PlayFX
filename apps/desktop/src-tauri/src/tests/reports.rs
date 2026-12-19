use std::collections::VecDeque;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tauri::Manager;

use super::commands::{invoke, mock, mock_with_acl, run};
use super::fake::FakeCore;
use crate::reports::*;

/// A synthetic crash report in macOS's .ips format (made up for these tests: no real one, they carry identifiers).
/// Everything a report must never carry is marked FORBIDDEN, or sits under /Users/jappleseed.
const IPS: &str = include_str!("fixtures/PlayFX-2026-12-18-112233.ips");
const IPS_ID: &str = "PlayFX-2026-12-18-112233";
const SIGNATURE: &str = "EXC_BAD_ACCESS SIGSEGV · psrp-desktop+0x1a2b3c · psrp-desktop+0xbadf0 · VTDecompressionSessionDecodeFrame";

/// A folder of its own under the system's temporary folder, removed afterwards.
struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let dir = std::env::temp_dir().join(format!("playfx-reports-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::SeqCst)));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("temp dir");
        Self(dir)
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Posts nowhere: records each body and answers from `replies` (then "id-<n>").
#[derive(Default)]
struct FakeSender {
    sent: Mutex<Vec<(String, String)>>,
    replies: Mutex<VecDeque<Result<String, SendError>>>,
}

impl FakeSender {
    fn leak(self) -> &'static FakeSender {
        Box::leak(Box::new(self))
    }

    fn failing(error: &str) -> Self {
        Self::replying(std::iter::repeat_n(Err(SendError::again(error)), 10))
    }

    fn replying(replies: impl IntoIterator<Item = Result<String, SendError>>) -> Self {
        Self { replies: Mutex::new(replies.into_iter().collect()), ..Default::default() }
    }

    fn bodies(&self) -> Vec<Value> {
        self.sent.lock().expect("sent").iter().map(|(_, body)| serde_json::from_str(body).expect("json body")).collect()
    }
}

impl Sender for FakeSender {
    fn send(&self, url: &tauri::Url, body: &str) -> Result<String, SendError> {
        let mut sent = self.sent.lock().expect("sent");
        sent.push((url.to_string(), body.to_string()));
        let n = sent.len();
        self.replies.lock().expect("replies").pop_front().unwrap_or_else(|| Ok(format!("id-{n}")))
    }
}

fn app_info() -> AppInfo {
    AppInfo { version: "0.2.4".into(), commit: "ab89fc1".into(), os: "macOS 27.2".into(), model: "Mac14,2".into(), arch: "arm64".into() }
}

/// A reports service on test folders: `crashes` as DiagnosticReports, a log, its own error queue.
struct Fixture {
    dir: TempDir,
    reports: &'static Reports,
    sender: &'static FakeSender,
}

impl Fixture {
    fn new(sender: FakeSender) -> Self {
        Self::with_source(sender, CrashSource::Ips)
    }

    /// `crashes` as MetricKit's inbox instead.
    fn inbox(sender: FakeSender) -> Self {
        Self::with_source(sender, CrashSource::MetricKit)
    }

    fn with_source(sender: FakeSender, source: CrashSource) -> Self {
        let dir = TempDir::new();
        std::fs::create_dir_all(dir.path("crashes")).expect("crashes");
        let paths = Paths { dir: dir.path("data/reports"), log: dir.path("playfx.log"), crashes: dir.path("crashes"), source };
        let sender = sender.leak();
        let queue: &'static ErrorQueue = Box::leak(Box::default());
        let reports = Box::leak(Box::new(Reports::new(
            paths,
            queue,
            sender,
            Ok("http://127.0.0.1:9/v1/reports".parse().expect("url")),
            app_info(),
            vec!["jappleseed".into(), "Johnny Appleseed".into()],
        )));
        Self { dir, reports, sender }
    }

    fn log(&self, text: &str) {
        std::fs::write(&self.reports.paths.log, text).expect("log");
    }

    fn crash_file(&self, name: &str, contents: &str) {
        std::fs::write(self.reports.paths.crashes.join(name), contents).expect("crash file");
    }
}

// Time.

#[test]
fn times_are_iso_utc() {
    assert_eq!(iso_utc(0), "1970-01-01T00:00:00Z");
    assert_eq!(iso_utc(951_782_400), "2000-02-29T00:00:00Z");
    assert_eq!(iso_utc(1_797_589_353), "2026-12-18T10:22:33Z");
    assert_eq!(iso_utc(-1), "1969-12-31T23:59:59Z");
    assert!(now_iso().ends_with('Z') && now_iso().len() == 20);
    assert_eq!(ips_time("2026-12-18 11:22:33.00 +0100").as_deref(), Some("2026-12-18T10:22:33Z"));
    assert_eq!(ips_time("2026-12-18 05:22:33.1234 -0500").as_deref(), Some("2026-12-18T10:22:33Z"));
    assert_eq!(ips_time("2027-01-01 00:30:00 +0100").as_deref(), Some("2026-12-31T23:30:00Z"));
    assert_eq!(ips_time("2024-03-01 00:00:00 +0000").as_deref(), Some("2024-03-01T00:00:00Z"));
    for bad in ["", "2026-12-18", "2026-12-18 11:22:33", "2026-12-18 11:22:33 0100", "2026-12-18 11:22:33 +01", "2026-13-18 11:22:33 +0000",
        "2026-12-18 25:00:00 +0000", "2026-12 11:22:33 +0000", "x-12-18 11:22:33 +0000", "2026-12-18 11:22 +0000", "2026-12-18 11:22:33 +01x0"]
    {
        assert_eq!(ips_time(bad), None, "{bad}");
    }
}

// The error queue.

#[test]
fn messages_of_the_same_shape_count_as_one() {
    assert_eq!(normalize(r#"decode failed: frame 1234 at 0x1a2b "abc""#), r#"decode failed: frame # at # "…""#);
    assert_eq!(normalize("deadbeef1 and cafe"), "# and cafe");
    assert_eq!(source_of("webview::http://localhost:1420/src/main.tsx:12"), "webview");
    assert_eq!(source_of("streamcore::video"), "streamcore::video");
    assert_eq!(message_of("[2026-12-18][10:22:33][streamcore::video][ERROR] it broke", "streamcore::video", log::Level::Error), "it broke");
    assert_eq!(message_of("[2026-12-18][10:22:33][ERROR][webview] it broke", "webview", log::Level::Error), "it broke");
    assert_eq!(message_of("unformatted", "x", log::Level::Error), "unformatted");
}

/// Through fern as the log plugin chains its targets: a target gets the message after the plugin's formatter ran.
#[test]
fn a_chained_target_gets_the_message_back_out_of_the_plugins_format() {
    use tauri_plugin_log::fern;
    let queue: &'static ErrorQueue = Box::leak(Box::default());
    let ours = fern::Dispatch::new()
        .level(log::LevelFilter::Error)
        .chain(fern::Output::call(|record| queue.record_log(record.target(), record.level(), &record.args().to_string())));
    let (_, logger) = fern::Dispatch::new()
        .format(|out, message, record| out.finish(format_args!("[2026-12-18][10:22:33][{}][{}] {message}", record.level(), record.target())))
        .chain(ours)
        .into_log();
    for (level, message) in [(log::Level::Error, "decode failed: frame 12"), (log::Level::Warn, "console asleep")] {
        logger.log(&log::Record::builder().level(level).target("streamcore::video").args(format_args!("{message}")).build());
    }
    let entries = queue.entries();
    assert_eq!(entries.len(), 1);
    assert_eq!((entries[0].source.as_str(), entries[0].message.as_str()), ("streamcore::video", "decode failed: frame 12"));
}

#[test]
fn the_queue_dedupes_counts_and_keeps_the_last_time() {
    let queue = ErrorQueue::default();
    queue.record("streamcore::video", "decode failed: frame 12", "2026-12-18T10:00:00Z".into());
    queue.record("streamcore::video", "decode failed: frame 13", "2026-12-18T10:00:05Z".into());
    queue.record("webview", "decode failed: frame 12", "2026-12-18T10:00:06Z".into());
    assert_eq!(
        queue.entries(),
        [
            ErrorEntry { at: "2026-12-18T10:00:05Z".into(), source: "streamcore::video".into(), message: "decode failed: frame 12".into(), count: 2 },
            ErrorEntry { at: "2026-12-18T10:00:06Z".into(), source: "webview".into(), message: "decode failed: frame 12".into(), count: 1 },
        ]
    );
    // Long messages are kept to twice what's sent (the report cuts them after scrubbing).
    queue.record("x", &"a".repeat(5000), "2026-12-18T10:00:07Z".into());
    assert_eq!(queue.entries()[2].message.len(), 2 * MAX_MESSAGE);
}

#[test]
fn the_queue_keeps_the_100_most_recently_seen() {
    let queue = ErrorQueue::default();
    for n in 0..MAX_ERRORS {
        queue.record("src", &format!("error {}", "x".repeat(n + 1)), format!("2026-12-18T10:{:02}:{:02}Z", n / 60, n % 60));
    }
    // The first one seen again: now the most recent.
    queue.record("src", "error x", "2026-12-18T11:00:00Z".into());
    queue.record("src", "a new one", "2026-12-18T11:00:01Z".into());
    let entries = queue.entries();
    assert_eq!(entries.len(), MAX_ERRORS);
    assert!(entries.iter().any(|e| e.message == "error x" && e.count == 2));
    assert!(entries.iter().any(|e| e.message == "a new one"));
    // The least recently seen ("error xx", at 10:00:01) made room.
    assert!(!entries.iter().any(|e| e.message == "error xx"));
}

#[test]
fn the_queue_records_error_entries_but_never_its_own() {
    let queue = ErrorQueue::default();
    queue.record_log("streamcore::video", log::Level::Error, "[2026-12-18][10:22:33][streamcore::video][ERROR] it broke");
    queue.record_log("streamcore::video", log::Level::Warn, "[x][streamcore::video][WARN] expected");
    queue.record_log("desktop_lib::reports", log::Level::Error, "[x][desktop_lib::reports][ERROR] mine");
    let entries = queue.entries();
    assert_eq!(entries.len(), 1);
    assert_eq!((entries[0].source.as_str(), entries[0].message.as_str()), ("streamcore::video", "it broke"));
    let _target = error_target();
}

#[test]
fn the_queue_persists_and_counts_what_came_before_it_opened() {
    let dir = TempDir::new();
    let path = dir.path("reports/errors.json");
    // No file yet: nothing to save.
    let queue = ErrorQueue::default();
    queue.record("src", "before launch 1", "2026-12-18T10:00:00Z".into());
    assert_eq!(queue.save(), Ok(()));
    queue.open(path.clone()).expect("open");
    queue.record("src", "after launch 2", "2026-12-18T10:00:01Z".into());
    queue.save().expect("save");
    // The next launch: the saved ones, plus a same-shaped one from its own start, counted together.
    let next = ErrorQueue::default();
    next.record("src", "before launch 9", "2026-12-18T11:00:00Z".into());
    next.open(path.clone()).expect("reopen");
    let entries = next.entries();
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0].count, 2);
    assert_eq!(entries[0].at, "2026-12-18T11:00:00Z");
    next.save().expect("save");
    // Nothing changed since: no write.
    std::fs::write(&path, "[]").expect("overwrite");
    next.save().expect("save");
    assert_eq!(std::fs::read_to_string(&path).expect("read"), "[]");
    // An unreadable file says so, and is started again empty: the next save replaces it.
    std::fs::write(&path, "{").expect("corrupt");
    let broken = ErrorQueue::default();
    assert!(broken.open(path.clone()).is_err_and(|e| e.contains("errors.json")));
    assert!(broken.entries().is_empty());
    broken.save().expect("save");
    assert_eq!(std::fs::read_to_string(&path).expect("read"), "[]");
    broken.record("src", "after the bad file", "t".into());
    broken.save().expect("save");
    assert!(std::fs::read_to_string(&path).expect("read").contains("after the bad file"));
}

#[test]
fn clearing_keeps_what_was_counted_since() {
    let queue = ErrorQueue::default();
    queue.record("a", "one", "t1".into());
    queue.record("b", "two", "t1".into());
    let sent: Vec<Carried> = queue.snapshot().into_iter().map(|(_, carried)| carried).collect();
    queue.record("a", "one", "t2".into());
    queue.clear(&sent);
    let left = [ErrorEntry { at: "t2".into(), source: "a".into(), message: "one".into(), count: 1 }];
    assert_eq!(queue.entries(), left);
    // A second report that carried the same occurrences (two previews of the same queue) takes out nothing more:
    // what was counted since was in neither.
    queue.clear(&sent);
    assert_eq!(queue.entries(), left);
    let rest: Vec<Carried> = queue.snapshot().into_iter().map(|(_, carried)| carried).collect();
    queue.clear(&rest);
    assert!(queue.entries().is_empty());
    // Dropped and seen again: a new entry, which an old report's occurrences don't reach.
    queue.record("a", "one", "t3".into());
    queue.clear(&sent);
    assert_eq!(queue.entries().len(), 1);
}

// Scrubbing.

fn scrubber() -> Scrubber {
    Scrubber::new(["jappleseed", "Johnny Appleseed", "Living Room PS5", "PS", " ", "Jappleseeds-MacBook-Pro"])
}

#[test]
fn the_scrubber_takes_out_each_kind_of_personal_text() {
    let s = scrubber();
    let cases = [
        // The home folder, the account and full names (case-insensitive), the redact list.
        ("/Users/jappleseed/Library/Logs/x.log", "~/Library/Logs/x.log"),
        ("opened /Users/someone-else/Movies", "opened ~/Movies"),
        ("JAPPLESEED signed in as johnny appleseed", "<redacted> signed in as <redacted>"),
        ("Connecting to living room ps5", "Connecting to <redacted>"),
        // Short entries (PS, blank) aren't used: "PS5" stays.
        ("a PS5 console", "a PS5 console"),
        ("Jappleseeds-MacBook-Pro is the host", "<redacted> is the host"),
        // Addresses.
        ("console at 192.168.1.20:9295", "console at <ip>:9295"),
        ("not an address: 999.1.1.1, a version 0.2.4", "not an address: 999.1.1.1, a version 0.2.4"),
        ("via fe80::1c2b:3d4e:5f60:7182%en0 and 2001:db8::8a2e:370:7334", "via <ip> and <ip>"),
        ("[::1]:8080", "[<ip>]:8080"),
        ("mac aa:bb:cc:dd:ee:ff or AA-BB-CC-DD-EE-01", "mac <mac> or <mac>"),
        // A key and its address, with no space between.
        ("addr:fe80::1 ip:2001:db8::5", "addr:<ip> ip:<ip>"),
        ("host:2001:db8:85a3::8a2e:370:7334, v:2001:db8::5", "host:<ip>, v:<ip>"),
        ("at 192.168.001.005:9295", "at <ip>:9295"),
        // Host IDs and MACs with no separators.
        ("Waking A1B2C3D4E5F6 (mac 1c98c1234567)", "Waking <mac> (mac <mac>)"),
        ("mail jane.doe+psn@example.co.uk now", "mail <email> now"),
        ("found Janes-PS5.local and ps5.lan", "found <host> and ps5.lan"),
        // Credentials, as StreamCore's Log.swift redacts them.
        ("Authorization: Bearer abc.def-123", "Authorization: Bearer <redacted>"),
        (r#"{"access_token": "eyJabc", "npsso":"x"}"#, r#"{"access_token":"<redacted>", "npsso":"<redacted>"}"#),
        ("GET /x?code=abc123&state=1", "GET /x?code=<redacted>&state=1"),
        ("POST oauth/token/abcdef?x", "POST oauth/token/<redacted>?x"),
        ("rp_key: 0123456789abcdef, AccountID=AAAAAAAAAAA=", "rp_key: <redacted>, AccountID=<redacted>"),
    ];
    for (raw, want) in cases {
        assert_eq!(s.scrub(raw), want, "{raw}");
    }
}

#[test]
fn the_scrubber_leaves_code_and_times_alone() {
    let s = Scrubber::new(Vec::<String>::new());
    for text in [
        "[2026-12-18][10:22:33][streamcore::video][ERROR] decode failed",
        "desktop_lib::updates::check at 12:34:56.789",
        "std::sync::Mutex<T>::lock and Vec::<u8>::new",
        "Frame 0x1a2b3c in psrp-desktop",
        "image 1a2b3c4d-5e6f-7081-92a3-b4c5d6e7f809 at 0x0000000104a1b2c3",
        "<redacted> <ip> <mac> <email> <host>",
    ] {
        assert_eq!(s.scrub(text), text);
    }
}

#[test]
fn the_scrubber_is_idempotent() {
    let s = Scrubber::new(["act", "jappleseed", "red", "host"]);
    let samples = [
        "xjappleseed1.2.3.4 from /Users/jappleseed/x via jappleseed@example.com",
        "redacted <redacted> and <ip> host.local hosting",
        "Bearer token123 code=abc rp_key=abcdefgh 10.0.0.1 ::1 fe80::1%en0 aa:bb:cc:dd:ee:ff",
        "a1.2.3.4.local mac ab:cd:ef:01:23:45:67 2001:db8::1.local",
        &format!("{} jappleseed {}", "x".repeat(300), "act ".repeat(20)),
    ];
    for sample in samples {
        let once = s.scrub(sample);
        assert_eq!(s.scrub(&once), once, "{sample}");
        assert!(!once.contains("jappleseed"), "{once}");
    }
}

// Crashes.

#[test]
fn the_crash_is_the_whitelist_of_the_ips() {
    let crash = parse_ips(IPS).expect("crash");
    assert_eq!(crash.signature, SIGNATURE);
    assert_eq!(crash.at, "2026-12-18T10:22:33Z");
    assert_eq!(crash.faulting_thread, 4);
    assert_eq!(crash.termination.as_deref(), Some("Namespace SIGNAL, Code 11, Segmentation fault: 11"));
    assert_eq!(crash.asi, ["Fatal error: unexpectedly found nil in /Users/jappleseed/src/StreamCore/Decoder.swift"]);
    // The crashed thread and thread 0 whole, every other one's first 20 frames.
    let frames: Vec<(usize, bool, usize)> = crash.threads.iter().map(|t| (t.id, t.crashed, t.frames.len())).collect();
    assert_eq!(frames, [(0, false, 30), (1, false, 20), (2, false, 20), (3, false, 20), (4, true, 44), (5, false, 20), (6, false, 20)]);
    let value = serde_json::to_value(&crash).expect("json");
    let keys = |v: &Value| {
        let mut keys = v.as_object().map(|o| o.keys().cloned().collect::<Vec<_>>()).unwrap_or_default();
        keys.sort();
        keys
    };
    assert_eq!(keys(&value), ["asi", "at", "exception", "faultingThread", "images", "signature", "termination", "threads"]);
    assert_eq!(
        value["exception"],
        json!({"type": "EXC_BAD_ACCESS", "signal": "SIGSEGV", "codes": "0x0000000000000001, 0x0000000000000000", "subtype": "KERN_INVALID_ADDRESS at 0x0000000000000000"})
    );
    assert_eq!(keys(&value["threads"][4]), ["crashed", "frames", "id", "name", "queue"]);
    assert_eq!(value["threads"][0]["queue"], json!("com.apple.main-thread"));
    assert_eq!(value["threads"][0]["frames"][5], json!({"image": 1, "offset": 0x1a2b3c + 40, "symbol": "-[NSApplication run]"}));
    assert_eq!(value["threads"][4]["frames"][43], json!({"offset": 0x77}));
    assert_eq!(
        value["images"][0],
        json!({"name": "psrp-desktop", "uuid": "1a2b3c4d-5e6f-7081-92a3-b4c5d6e7f809", "base": 4_294_967_296_u64, "size": 23_068_672, "arch": "arm64"})
    );
    assert_eq!(value["images"][4], json!({"name": "", "uuid": "00000000-0000-0000-0000-000000000000", "base": 0, "size": 0, "arch": ""}));
}

#[test]
fn a_crash_report_carries_nothing_that_names_the_user_or_the_mac() {
    let crash = parse_ips(IPS).expect("crash");
    let errors = [ErrorEntry { at: "t".into(), source: "webview".into(), message: "failed for /Users/jappleseed/x".into(), count: 1 }];
    let log = "line at /Users/jappleseed/Library\nconnected to 10.0.0.7";
    let contents = Contents { kind: Kind::Crash, description: Some("ignored for crashes"), crash: Some(&crash), errors: &errors, log };
    let built = build(&app_info(), &contents, &scrubber());
    for forbidden in [
        "FORBIDDEN", "jappleseed", "incident", "crashReporterKey", "userID", "bootSessionUUID", "sleepWakeUUID", "procPath", "parentProc",
        "coalition", "\"path\"", "vmRegionInfo", "vmregioninfo", "storeInfo", "wakeTime", "10.0.0.7", "ignored for crashes", "symbolLocation",
        "threadState", "modelCode", "sharedCache",
    ] {
        assert!(!built.body.contains(forbidden), "{forbidden} in the report");
    }
    let body: Value = serde_json::from_str(&built.body).expect("json");
    assert_eq!(body["crash"]["threads"][4]["name"], json!("decode <ip> on <host>"));
    assert_eq!(body["crash"]["asi"], json!(["Fatal error: unexpectedly found nil in ~/src/StreamCore/Decoder.swift"]));
    assert_eq!(body["log"], json!("line at ~/Library\nconnected to <ip>"));
    assert_eq!(body["errors"][0]["message"], json!("failed for ~/x"));
    assert!(body.get("description").is_none());
}

#[test]
fn reports_that_are_not_crashes_are_refused() {
    let header = r#"{"bundleID":"dev.deblanco.playfx"}"#;
    assert!(parse_ips(header).is_err_and(|e| e.contains("one line")));
    assert!(parse_ips("not json\n{}").is_err_and(|e| e.contains("header")));
    assert!(parse_ips(&format!("{header}\nnot json")).is_err_and(|e| e.contains("report")));
    assert!(parse_ips(&format!("{header}\n{{\"threads\": []}}")).is_err_and(|e| e.contains("not a crash")));
    assert!(parse_ips(&format!("{header}\n{{\"exception\": {{}}}}")).is_err_and(|e| e.contains("threads")));
    // A bare one: defaults everywhere, the time it was read.
    let bare = parse_ips(&format!("{header}\n{{\"exception\": {{\"type\": \"EXC_CRASH\"}}, \"threads\": [{{\"frames\": [{{}}]}}], \"termination\": {{\"flags\": 0}}, \"asi\": []}}"))
        .expect("bare crash");
    assert_eq!(bare.signature, "EXC_CRASH · ???+0x0");
    assert_eq!(bare.termination, None);
    assert!(bare.asi.is_empty());
    assert!(bare.at.ends_with('Z'));
    assert!(is_ours(header));
    assert!(!is_ours(r#"{"bundleID":"com.example.other"}"#));
    assert!(!is_ours("not json"));
}

#[test]
fn signatures_name_the_exception_and_the_first_three_frames() {
    let exception = |kind: &str, signal: &str| Exception { kind: kind.into(), signal: signal.into(), codes: String::new(), subtype: None };
    let images = [Image { name: "psrp-desktop".into(), uuid: String::new(), base: 0, size: 0, arch: "arm64".into() }];
    let frame = |image: Option<u64>, offset: u64, symbol: Option<&str>| Frame { image, offset, symbol: symbol.map(str::to_string) };
    let thread = Thread {
        id: 0,
        crashed: true,
        name: None,
        queue: None,
        frames: vec![frame(Some(0), 0xabc, None), frame(Some(7), 0x10, None), frame(None, 0x20, Some("main")), frame(Some(0), 1, None)],
    };
    assert_eq!(signature(&exception("EXC_CRASH", "SIGABRT"), Some(&thread), &images), "EXC_CRASH SIGABRT · psrp-desktop+0xabc · ???+0x10 · main");
    assert_eq!(signature(&exception("", ""), Some(&thread), &images), "psrp-desktop+0xabc · ???+0x10 · main");
    assert_eq!(signature(&exception("EXC_BREAKPOINT", "SIGTRAP"), None, &images), "EXC_BREAKPOINT SIGTRAP");
}

// Building reports.

#[test]
fn reports_are_cut_to_their_limits() {
    let errors: Vec<ErrorEntry> = (0..150)
        .map(|n| ErrorEntry { at: format!("2026-12-18T10:{:02}:{:02}Z", n / 60, n % 60), source: "s".into(), message: format!("{n} {}", "m".repeat(1500)), count: 1 })
        .collect();
    let log: String = (0..500).map(|n| format!("line {n}\n")).collect();
    let description = "d".repeat(5000);
    let manual = Contents { kind: Kind::Manual, description: Some(&description), crash: None, errors: &errors, log: &log };
    let built = build(&app_info(), &manual, &scrubber());
    let body: Value = serde_json::from_str(&built.body).expect("json");
    assert_eq!(body["schema"], json!(1));
    assert_eq!(body["kind"], json!("manual"));
    assert_eq!(body["app"], json!({"version": "0.2.4", "commit": "ab89fc1", "os": "macOS 27.2", "model": "Mac14,2", "arch": "arm64"}));
    assert_eq!(body["description"].as_str().map(|d| d.chars().count()), Some(MAX_DESCRIPTION));
    assert_eq!(body["log"].as_str().map(|l| l.lines().count()), Some(LOG_LINES));
    assert!(body["log"].as_str().is_some_and(|l| l.ends_with("line 499")));
    // The 100 most recent errors, oldest first, each message cut.
    let sent = body["errors"].as_array().expect("errors");
    assert_eq!(sent.len(), MAX_ERRORS);
    assert_eq!(sent[0]["at"], json!("2026-12-18T10:00:50Z"));
    assert!(sent.iter().all(|e| e["message"].as_str().is_some_and(|m| m.chars().count() == MAX_MESSAGE)));
    assert_eq!(built.errors.len(), MAX_ERRORS);
    // An error report: 50 lines.
    let error = Contents { kind: Kind::Error, description: Some("dropped"), crash: None, errors: &errors[..1], log: &log };
    let body: Value = serde_json::from_str(&build(&app_info(), &error, &scrubber()).body).expect("json");
    assert_eq!(body["kind"], json!("error"));
    assert_eq!(body["log"].as_str().map(|l| l.lines().count()), Some(ERROR_LOG_LINES));
    assert!(body.get("description").is_none() && body.get("crash").is_none());
}

#[test]
fn an_oversized_report_drops_the_log_then_other_threads_then_errors() {
    let mut crash = parse_ips(IPS).expect("crash");
    let big = |n: usize| (0..n).map(|i| Frame { image: Some(0), offset: i as u64, symbol: Some("s".repeat(200)) }).collect::<Vec<_>>();
    for thread in &mut crash.threads {
        thread.frames = big(if thread.crashed || thread.id == 0 { 100 } else { 400 });
    }
    let errors: Vec<ErrorEntry> =
        (0..100).map(|n| ErrorEntry { at: format!("2026-12-18T10:00:{n:02}Z"), source: "s".into(), message: "e".repeat(1000), count: 1 }).collect();
    // Two bytes a character: within the Worker's 256 Ki characters, not within 512 KiB with the crash.
    let line = "é".repeat(1300);
    let log = vec![line.as_str(); 200].join("\n");
    let size = |built: &Built| built.body.len();
    let body = |built: &Built| serde_json::from_str::<Value>(&built.body).expect("json");
    // Only the log is too much: some of its oldest lines go.
    let contents = Contents { kind: Kind::Crash, description: None, crash: Some(&crash), errors: &[], log: &log };
    let mut small = crash.clone();
    small.threads.retain(|t| t.crashed || t.id == 0);
    let built = build(&app_info(), &Contents { crash: Some(&small), ..contents }, &scrubber());
    assert!(size(&built) <= MAX_BODY);
    let lines = body(&built)["log"].as_str().map(|l| l.lines().count()).unwrap_or_default();
    assert!((100..200).contains(&lines), "{lines}");
    // With every thread too: the log goes, then other threads, from the last.
    let built = build(&app_info(), &contents, &scrubber());
    assert!(size(&built) <= MAX_BODY);
    let all = body(&built);
    assert_eq!(all["log"], json!(""));
    let ids: Vec<u64> = all["crash"]["threads"].as_array().expect("threads").iter().filter_map(|t| t["id"].as_u64()).collect();
    assert_eq!(ids[..2], [0, 1]);
    assert!(ids.contains(&4) && ids.len() < 7, "{ids:?}");
    // With the errors too: then the oldest errors, and only those sent leave the queue.
    let mut huge = crash.clone();
    for thread in &mut huge.threads {
        thread.frames = big(if thread.crashed || thread.id == 0 { 700 } else { 10 });
    }
    let built = build(&app_info(), &Contents { crash: Some(&huge), errors: &errors, ..contents }, &scrubber());
    assert!(size(&built) <= MAX_BODY);
    let kept = body(&built);
    assert_eq!(kept["crash"]["threads"].as_array().map(Vec::len), Some(2));
    let sent = kept["errors"].as_array().expect("errors");
    assert!(!sent.is_empty() && sent.len() < 100);
    assert_eq!(built.errors.len(), sent.len());
    assert_eq!(built.errors.last().map(|e| e.at.as_str()), Some("2026-12-18T10:00:99Z"));
    // Nothing left to drop: sent as it is (the server refuses it).
    for thread in &mut huge.threads {
        thread.frames = big(2000);
    }
    let built = build(&app_info(), &Contents { crash: Some(&huge), errors: &[], ..contents }, &scrubber());
    assert!(size(&built) > MAX_BODY);
}

/// What the Worker refuses (its report schema) is cut before it goes: long symbols, names, the signature,
/// asi lines, sources and a log of long lines.
#[test]
fn reports_stay_within_the_workers_limits() {
    let mut crash = parse_ips(IPS).expect("crash");
    let symbol = format!("AGX::RenderContext<{}>::encode", "AGX::G14::Encoders, ".repeat(40));
    crash.signature = [symbol.as_str(); 3].join(" · ");
    crash.threads[4].frames[0].symbol = Some(symbol.clone());
    crash.threads[4].name = Some("n".repeat(300));
    crash.threads[4].queue = Some("q".repeat(300));
    crash.asi = (0..60).map(|n| format!("{n} {}", "a".repeat(2500))).collect();
    crash.termination = Some("t".repeat(600));
    crash.exception.subtype = Some("s".repeat(600));
    crash.images[0].name = "i".repeat(300);
    let errors = [ErrorEntry { at: "t".into(), source: "s".repeat(300), message: "😀".repeat(1000), count: 1 }];
    // 200 lines of about 1.4 KB: under 512 KiB, over the Worker's 256 Ki characters.
    let log = (0..200).map(|n| format!("{n} {}", "l".repeat(1400))).collect::<Vec<_>>().join("\n");
    let contents = Contents { kind: Kind::Crash, description: None, crash: Some(&crash), errors: &errors, log: &log };
    let built = build(&app_info(), &contents, &scrubber());
    assert!(built.body.len() <= MAX_BODY);
    let body: Value = serde_json::from_str(&built.body).expect("json");
    let units = |v: &Value| v.as_str().map_or(0, |s| s.encode_utf16().count());
    assert_eq!(units(&body["crash"]["signature"]), 500);
    assert_eq!(units(&body["crash"]["threads"][4]["frames"][0]["symbol"]), 512);
    assert_eq!(units(&body["crash"]["threads"][4]["name"]), 256);
    assert_eq!(units(&body["crash"]["threads"][4]["queue"]), 256);
    assert_eq!(body["crash"]["asi"].as_array().map(Vec::len), Some(50));
    assert!(body["crash"]["asi"].as_array().is_some_and(|lines| lines.iter().all(|l| units(l) == 2000)));
    assert_eq!(units(&body["crash"]["termination"]), 512);
    assert_eq!(units(&body["crash"]["exception"]["subtype"]), 512);
    assert_eq!(units(&body["crash"]["images"][0]["name"]), 256);
    assert_eq!(units(&body["errors"][0]["source"]), 200);
    // Cut as JavaScript counts: an emoji is two.
    assert_eq!(units(&body["errors"][0]["message"]), MAX_MESSAGE);
    let sent_log = body["log"].as_str().expect("log");
    assert!(sent_log.encode_utf16().count() <= 256 * 1024);
    assert!(sent_log.ends_with(&format!("199 {}", "l".repeat(1400))));
    assert!(sent_log.lines().count() > 150);
    // A single line over the limit on its own: cut.
    let line = "x".repeat(300 * 1024);
    let one = build(&app_info(), &Contents { kind: Kind::Manual, crash: None, log: &line, ..contents }, &scrubber());
    let body: Value = serde_json::from_str(&one.body).expect("json");
    assert_eq!(units(&body["log"]), 256 * 1024);
    // No exception and no frames: still a signature.
    let mut bare = crash.clone();
    bare.signature = String::new();
    let built = build(&app_info(), &Contents { crash: Some(&bare), ..contents }, &scrubber());
    assert_eq!(serde_json::from_str::<Value>(&built.body).expect("json")["crash"]["signature"], json!("unknown"));
}

/// One report of each kind, written for the Worker's tests to check against its schema when
/// PLAYFX_WRITE_REPORT_FIXTURES names a folder (the playfx-reports repo checks them against its schema).
#[test]
fn one_report_of_each_kind_matches_the_contract() {
    let crash = parse_ips(IPS).expect("crash");
    let errors = [ErrorEntry { at: "2026-12-18T10:20:00Z".into(), source: "streamcore::video".into(), message: "decode failed: frame 12".into(), count: 3 }];
    let log = "[2026-12-18][10:20:00][streamcore::video][ERROR] decode failed: frame 12\n[2026-12-18][10:20:01][desktop_lib][INFO] PlayFX 0.2.4";
    let reports = [
        ("crash", Contents { kind: Kind::Crash, description: None, crash: Some(&crash), errors: &errors, log }),
        ("error", Contents { kind: Kind::Error, description: None, crash: None, errors: &errors, log }),
        ("manual", Contents { kind: Kind::Manual, description: Some("The picture froze after the console went to rest."), crash: None, errors: &[], log }),
    ];
    let out = std::env::var_os("PLAYFX_WRITE_REPORT_FIXTURES").map(PathBuf::from);
    for (name, contents) in reports {
        let built = build(&app_info(), &contents, &scrubber());
        let body: Value = serde_json::from_str(&built.body).expect("json");
        assert_eq!(body["kind"], json!(name));
        assert_eq!(body.get("crash").is_some(), name == "crash");
        assert_eq!(body.get("description").is_some(), name == "manual");
        if let Some(dir) = &out {
            std::fs::create_dir_all(dir).expect("fixtures folder");
            std::fs::write(dir.join(format!("{name}.json")), &built.body).expect("fixture");
        }
    }
}

// Sending.

#[test]
fn replies_give_the_id_or_say_what_went_wrong() {
    assert_eq!(reply_id(202, r#"{"id":"abc"}"#), Ok("abc".into()));
    assert_eq!(reply_id(200, r#"{"id":"abc"}"#), Ok("abc".into()));
    assert_eq!(reply_id(202, "{}"), Err(SendError::again("the server's reply has no report id")));
    // Refused for good: sent again, refused again.
    assert_eq!(reply_id(400, r#"{"error":"bad schema"}"#), Err(SendError::refused("the server refused it (400: bad schema)")));
    assert_eq!(reply_id(404, "not json"), Err(SendError::refused("the server refused it (404)")));
    assert_eq!(reply_id(413, ""), Err(SendError::refused("the report is too large")));
    // Worth another try later.
    assert_eq!(reply_id(408, ""), Err(SendError::again("the server timed out waiting for it (408)")));
    assert_eq!(reply_id(429, ""), Err(SendError::again("too many reports from this network; try again later")));
    assert_eq!(reply_id(503, ""), Err(SendError::again("the server had a problem (503)")));
}

#[test]
fn endpoints_are_the_workers_or_an_override_that_is_https_or_on_this_mac() {
    assert_eq!(endpoint(None).map(|u| u.to_string()), Ok(REPORTS_URL.into()));
    assert_eq!(endpoint(Some(" ")).map(|u| u.to_string()), Ok(REPORTS_URL.into()));
    for good in ["https://example.com/v1/reports", "http://127.0.0.1:8787/v1/reports", "http://localhost:8787/v1/reports"] {
        assert_eq!(endpoint(Some(good)).map(|u| u.to_string()), Ok(good.into()));
    }
    for bad in ["http://example.com/v1/reports", "ftp://127.0.0.1/x"] {
        assert!(endpoint(Some(bad)).is_err_and(|e| e.contains(ENDPOINT_ENV)), "{bad}");
    }
    assert!(endpoint(Some("reports")).is_err_and(|e| e.contains("isn't a URL")));
}

/// A server on 127.0.0.1 that answers each connection with the next of `replies` (status line, body), or never
/// (`None`), and hands back what it was sent.
fn server(replies: Vec<Option<(&'static str, &'static str)>>) -> (String, std::sync::mpsc::Receiver<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let url = format!("http://{}/v1/reports", listener.local_addr().expect("address"));
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for (stream, reply) in listener.incoming().flatten().zip(replies) {
            let request = read_request(&stream);
            let _ = tx.send(request);
            match reply {
                Some((status, body)) => answer(stream, status, body),
                None => std::thread::sleep(Duration::from_secs(2)),
            }
        }
    });
    (url, rx)
}

fn read_request(mut stream: &TcpStream) -> String {
    let mut request = Vec::new();
    let mut buffer = [0u8; 4096];
    loop {
        let text = String::from_utf8_lossy(&request).to_string();
        if let Some((head, body)) = text.split_once("\r\n\r\n") {
            let length = head
                .lines()
                .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|n| n.trim().parse::<usize>().unwrap_or(0)))
                .unwrap_or(0);
            if body.len() >= length {
                return text;
            }
        }
        match stream.read(&mut buffer) {
            Ok(0) | Err(_) => return text,
            Ok(n) => request.extend_from_slice(&buffer[..n]),
        }
    }
}

fn answer(mut stream: TcpStream, status: &str, body: &str) {
    let reply = format!("HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
    let _ = stream.write_all(reply.as_bytes());
}

#[test]
fn the_http_sender_posts_json_and_reads_the_reply() {
    let (url, requests) = server(vec![
        Some(("202 Accepted", r#"{"id":"0f8e"}"#)),
        Some(("200 OK", r#"{"id":"ok"}"#)),
        Some(("400 Bad Request", r#"{"error":"kind: expected crash, error or manual"}"#)),
        Some(("500 Internal Server Error", "")),
        None,
    ]);
    let url: tauri::Url = url.parse().expect("url");
    let sender = HttpSender { timeout: Duration::from_secs(1) };
    let body = r#"{"schema": 1, "kind": "manual"}"#;
    assert_eq!(sender.send(&url, body), Ok("0f8e".into()));
    let request = requests.recv_timeout(Duration::from_secs(5)).expect("request");
    assert!(request.starts_with("POST /v1/reports HTTP/1.1"), "{request}");
    assert!(request.to_ascii_lowercase().contains("content-type: application/json"), "{request}");
    assert!(request.ends_with(body), "{request}");
    assert_eq!(sender.send(&url, body), Ok("ok".into()));
    assert_eq!(sender.send(&url, body), Err(SendError::refused("the server refused it (400: kind: expected crash, error or manual)")));
    assert_eq!(sender.send(&url, body), Err(SendError::again("the server had a problem (500)")));
    let started = Instant::now();
    assert_eq!(sender.send(&url, body), Err(SendError::again("no answer from the server in 1 s")));
    assert!(started.elapsed() < Duration::from_secs(2));
    // Nobody listening.
    let closed = TcpListener::bind("127.0.0.1:0").expect("bind");
    let nowhere: tauri::Url = format!("http://{}/v1/reports", closed.local_addr().expect("address")).parse().expect("url");
    drop(closed);
    assert_eq!(sender.send(&nowhere, body), Err(SendError::again("couldn't reach the server")));
}

// The service.

#[test]
fn the_first_look_counts_every_crash_already_there_as_seen() {
    let f = Fixture::new(FakeSender::default());
    f.crash_file("PlayFX-2026-01-01-000000.ips", IPS);
    assert_eq!(f.reports.scan(), Ok(vec![]));
    assert_eq!(f.reports.pending(), json!({"crashes": [], "errors": 0}));
    // A new one, next launch: kept with the log as it is now.
    f.log("[INFO] the session that crashed\n[ERROR] decode failed");
    f.crash_file(&format!("{IPS_ID}.ips"), IPS);
    // Not ours, not a report, retired, unreadable as a crash: skipped.
    f.crash_file("Other-2026-12-18-112233.ips", &IPS.replacen("dev.deblanco.playfx", "com.example.other", 1));
    f.crash_file("notes.txt", IPS);
    f.crash_file("PlayFX-broken.ips", "{\"bundleID\":\"dev.deblanco.playfx\"}\nnot json");
    std::fs::create_dir_all(f.reports.paths.crashes.join("Retired")).expect("retired");
    std::fs::write(f.reports.paths.crashes.join("Retired/PlayFX-old.ips"), IPS).expect("retired crash");
    assert_eq!(f.reports.scan(), Ok(vec![IPS_ID.to_string()]));
    assert_eq!(f.reports.pending(), json!({"crashes": [{"id": IPS_ID, "at": "2026-12-18T10:22:33Z", "signature": SIGNATURE}], "errors": 0}));
    let pending = f.reports.pending_crashes();
    assert_eq!(pending[0].1.log, "[INFO] the session that crashed\n[ERROR] decode failed");
    // A write cut short isn't a crash waiting.
    let pending_dir = f.reports.paths.dir.join("pending");
    std::fs::copy(pending_dir.join(format!("{IPS_ID}.json")), pending_dir.join("PlayFX-2026-12-19-000000.json.partial")).expect("partial");
    assert_eq!(f.reports.pending_crashes().len(), 1);
    // Seen: not found again. macOS deleting one: forgotten.
    assert_eq!(f.reports.scan(), Ok(vec![]));
    std::fs::remove_file(f.reports.paths.crashes.join("PlayFX-2026-01-01-000000.ips")).expect("remove");
    assert_eq!(f.reports.scan(), Ok(vec![]));
    let state: Value = serde_json::from_str(&std::fs::read_to_string(f.reports.paths.dir.join("state.json")).expect("state")).expect("json");
    assert_eq!(state, json!({"seen": [IPS_ID, "PlayFX-broken"]}));
}

fn state(f: &Fixture) -> Value {
    serde_json::from_str(&std::fs::read_to_string(f.reports.paths.dir.join("state.json")).expect("state")).expect("json")
}

/// A crash report macOS is still writing when PlayFX looks is read again at the next look; one that never becomes
/// readable is skipped after [`READ_TRIES`] looks.
#[test]
fn a_crash_report_still_being_written_is_read_again() {
    let f = Fixture::new(FakeSender::default());
    f.reports.scan().expect("first look");
    let half = (0..=IPS.len() / 2).rev().find(|i| IPS.is_char_boundary(*i)).unwrap_or(0);
    f.crash_file(&format!("{IPS_ID}.ips"), &IPS[..half]);
    assert_eq!(f.reports.scan(), Ok(vec![]));
    assert_eq!(state(&f), json!({"seen": [], "tries": {IPS_ID: 1}}));
    f.crash_file(&format!("{IPS_ID}.ips"), IPS);
    assert_eq!(f.reports.scan(), Ok(vec![IPS_ID.to_string()]));
    assert_eq!(state(&f), json!({"seen": [IPS_ID]}));
    let header = IPS.lines().next().unwrap_or_default();
    f.crash_file("PlayFX-broken.ips", &format!("{header}\nnot json"));
    for _ in 0..READ_TRIES {
        assert_eq!(f.reports.scan(), Ok(vec![]));
    }
    assert_eq!(state(&f), json!({"seen": [IPS_ID, "PlayFX-broken"]}));
    // Given up on: not read again.
    f.crash_file("PlayFX-broken.ips", IPS);
    assert_eq!(f.reports.scan(), Ok(vec![]));
}

#[test]
fn an_ips_times_are_read_as_the_log_writes_times() {
    // The crash's time, not when macOS wrote the report (the header's, here 2 s later).
    let written_later = IPS.replacen("2026-12-18 11:22:33.00 +0100", "2026-12-18 11:22:35.00 +0100", 1);
    let times = CrashTimes { launched: Some("2026-12-18 11:00:01".into()), crashed: "2026-12-18 11:22:33".into() };
    assert_eq!(ips_times(&written_later), Some(times));
    // Without one, when it was written.
    let header = IPS.lines().next().unwrap_or_default();
    assert_eq!(ips_times(&format!("{header}\n{{}}")), Some(CrashTimes { launched: None, crashed: "2026-12-18 11:22:33".into() }));
    for bad in ["{}\n{}", "{\"timestamp\": \"yesterday\"}\n{}", "not json\n{}", "{}\n{\"captureTime\": \"2026-12-18 11:22\"}", ""] {
        assert_eq!(ips_times(bad), None, "{bad}");
    }
}

/// Relaunched within a second of the crash: the log the crash keeps ends where the crashed session's does, not
/// with the next launch's lines written by when macOS wrote the report.
#[test]
fn a_crash_keeps_none_of_the_next_launchs_log() {
    let f = Fixture::new(FakeSender::default());
    f.reports.scan().expect("first look");
    let launch = |time: &str| format!("[2026-12-18][{time}][INFO][desktop_lib] {} starting", crate::build_line("0.2.4", "e2b1f44", "macOS 27.2"));
    let crashed = [
        launch("09:30:00"),
        "[2026-12-18][09:59:59][ERROR][streamcore::video] decode failed".to_string(),
        "[2026-12-18][10:00:00][INFO][desktop_lib] the crashed session's last line".to_string(),
    ];
    let next = [
        launch("10:00:00"),
        "[2026-12-18][10:00:00][TRACE][streamcore] the next launch".to_string(),
        "[2026-12-18][10:00:01][TRACE][desktop_lib] the next launch, a second later".to_string(),
    ];
    f.log(&format!("{}\n{}\n", crashed.join("\n"), next.join("\n")));
    let ips = IPS
        .replacen("2026-12-18 11:22:33.00 +0100", "2026-12-18 10:00:01.00 +0100", 1)
        .replacen("2026-12-18 11:22:33.5000 +0100", "2026-12-18 10:00:00.3000 +0100", 1)
        .replacen("2026-12-18 11:00:01.0000 +0100", "2026-12-18 09:30:00.0000 +0100", 1);
    f.crash_file(&format!("{IPS_ID}.ips"), &ips);
    // A crash with no launch time: a lone launch in its second may be its own, so it is kept.
    let unlaunched = ips.replacen("\"procLaunch\"", "\"procLaunched\"", 1);
    f.crash_file("PlayFX-2026-12-18-100000.ips", &unlaunched);
    assert_eq!(f.reports.scan().map(|ids| ids.len()), Ok(2));
    let crashes: std::collections::BTreeMap<String, String> = f.reports.pending_crashes().into_iter().map(|(id, p)| (id, p.log)).collect();
    assert_eq!(crashes.get(IPS_ID), Some(&crashed.join("\n")));
    let kept = [&crashed[..], &next[..2]].concat().join("\n");
    assert_eq!(crashes.get("PlayFX-2026-12-18-100000"), Some(&kept));
}

/// A crash in its own launch line's second (launched late in a second, the line written during setup in the next,
/// a crash right after it) keeps its own session's log, not the one before; a second launch in that second is the
/// next session's and is still left out.
#[test]
fn a_crash_in_its_own_launch_second_keeps_its_log() {
    let f = Fixture::new(FakeSender::default());
    f.reports.scan().expect("first look");
    let launch = |time: &str| format!("[2026-12-18][{time}][INFO][desktop_lib] {} starting", crate::build_line("0.2.4", "e2b1f44", "macOS 27.2"));
    let before = [launch("09:00:00"), "[2026-12-18][09:00:05][INFO][desktop_lib] the session before".to_string()];
    let crashed = [launch("10:00:01"), "[2026-12-18][10:00:01][INFO][desktop_lib] attaching the Metal view".to_string()];
    let next = [launch("10:00:01"), "[2026-12-18][10:00:01][TRACE][streamcore] the next launch".to_string()];
    f.log(&format!("{}\n{}\n{}\n", before.join("\n"), crashed.join("\n"), next.join("\n")));
    let ips = IPS
        .replacen("2026-12-18 11:22:33.00 +0100", "2026-12-18 10:00:02.00 +0100", 1)
        .replacen("2026-12-18 11:22:33.5000 +0100", "2026-12-18 10:00:01.2000 +0100", 1)
        .replacen("2026-12-18 11:00:01.0000 +0100", "2026-12-18 10:00:00.8000 +0100", 1);
    f.crash_file(&format!("{IPS_ID}.ips"), &ips);
    let unlaunched = ips.replacen("\"procLaunch\"", "\"procLaunched\"", 1);
    f.crash_file("PlayFX-2026-12-18-100001.ips", &unlaunched);
    assert_eq!(f.reports.scan().map(|ids| ids.len()), Ok(2));
    let expected = [&before[..], &crashed[..]].concat().join("\n");
    for (id, pending) in f.reports.pending_crashes() {
        assert_eq!(pending.log, expected, "{id}");
    }
}

/// A crash keeps the log of the session that crashed, found by its time in playfx.log and the files rotated out of
/// it (not the log of whatever ran since); one macOS writes after launch's look is found by a later look.
#[test]
fn a_crash_keeps_the_log_of_its_own_session() {
    let f = Fixture::new(FakeSender::default());
    f.reports.scan().expect("first look");
    let dir = f.reports.paths.log.parent().expect("log folder").to_path_buf();
    std::fs::write(dir.join("playfx_2026-12-18_09-00-00.log"), "[2026-12-18][08:00:00][INFO][desktop_lib] an older session\n").expect("rotated");
    std::fs::write(
        dir.join("playfx_2026-12-18_11-30-00.log"),
        "[2026-12-18][11:20:00][INFO][desktop_lib] the session that crashed\n[2026-12-18][11:22:30][ERROR][streamcore::video] decode failed\n  \
         its second line\n[2026-12-18][11:22:40][INFO][desktop_lib] the next launch\n",
    )
    .expect("rotated");
    std::fs::write(dir.join("playfx_notes.txt"), "[2026-12-18][11:22:00][INFO][x] not the log\n").expect("other file");
    f.log("[2026-12-18][12:00:00][INFO][desktop_lib] an hour later\n");
    // Launch: the crash report isn't written yet.
    let launch = Instant::now();
    f.reports.rescan_after(launch);
    f.reports.tick(launch, false);
    assert!(f.reports.pending_crashes().is_empty());
    f.crash_file(&format!("{IPS_ID}.ips"), IPS);
    // A crash older than every line kept: the log as it is now.
    f.crash_file("PlayFX-2026-12-17-100000.ips", &IPS.replacen("2026-12-18 11:22:33.5000 +0100", "2026-12-17 10:00:00.5000 +0100", 1));
    f.reports.tick(launch + Duration::from_secs(10), false);
    assert!(f.reports.pending_crashes().is_empty());
    f.reports.tick(launch + RESCANS[0], false);
    let logs: Vec<(String, String)> = f.reports.pending_crashes().into_iter().map(|(id, p)| (id, p.log)).collect();
    assert_eq!(
        logs,
        [
            ("PlayFX-2026-12-17-100000".to_string(), "[2026-12-18][12:00:00][INFO][desktop_lib] an hour later".to_string()),
            (
                IPS_ID.to_string(),
                "[2026-12-18][08:00:00][INFO][desktop_lib] an older session\n[2026-12-18][11:20:00][INFO][desktop_lib] the session that crashed\n\
                 [2026-12-18][11:22:30][ERROR][streamcore::video] decode failed\n  its second line"
                    .to_string()
            ),
        ]
    );
    // The last look, then no more.
    f.crash_file("PlayFX-2026-12-18-120000.ips", IPS);
    f.reports.tick(launch + RESCANS[1], false);
    assert_eq!(f.reports.pending_crashes().len(), 3);
    f.crash_file("PlayFX-2026-12-18-130000.ips", IPS);
    f.reports.tick(launch + RESCANS[1] * 10, false);
    assert_eq!(f.reports.pending_crashes().len(), 3);
}

#[test]
fn a_missing_crash_folder_is_nothing_found() {
    let f = Fixture::new(FakeSender::default());
    std::fs::remove_dir_all(&f.reports.paths.crashes).expect("remove");
    assert_eq!(f.reports.scan(), Ok(vec![]));
    // The data folder can't be written (a file in its way): says so.
    let blocked = Fixture::new(FakeSender::default());
    std::fs::create_dir_all(blocked.dir.path("data")).expect("data");
    std::fs::write(blocked.dir.path("data/reports"), "").expect("file in the way");
    assert!(blocked.reports.scan().is_err());
}

/// A fixture with the fixture's crash pending.
fn with_pending_crash(sender: FakeSender) -> Fixture {
    let f = Fixture::new(sender);
    f.reports.scan().expect("first look");
    f.log("[ERROR] decode failed at 192.168.1.20\n");
    f.crash_file(&format!("{IPS_ID}.ips"), IPS);
    assert_eq!(f.reports.scan(), Ok(vec![IPS_ID.to_string()]));
    f
}

fn crash_request(id: &str) -> ReportRequest {
    ReportRequest { kind: RequestKind::Crash, crash_id: Some(id.into()), description: None }
}

/// Shows the report, then sends what was shown.
fn preview_and_send(reports: &Reports, request: &ReportRequest) -> Result<String, String> {
    let shown = reports.preview(request)?;
    reports.send(request, &shown)
}

#[test]
fn sending_a_crash_clears_it_and_the_errors_it_carried() {
    let f = with_pending_crash(FakeSender::default());
    f.reports.errors.record("webview", "a reply failed its schema", "2026-12-18T10:00:00Z".into());
    f.reports.configure(ReportSettings { auto: false, redact: vec!["Living Room".into()] });
    let preview = f.reports.preview(&crash_request(IPS_ID)).expect("preview");
    assert_eq!(f.reports.send(&crash_request(IPS_ID), &preview), Ok("id-1".into()));
    let sent = f.sender.sent.lock().expect("sent")[0].clone();
    assert_eq!((sent.0.as_str(), sent.1.as_str()), ("http://127.0.0.1:9/v1/reports", preview.as_str()));
    let body = &f.sender.bodies()[0];
    assert_eq!(body["crash"]["signature"], json!(SIGNATURE));
    assert_eq!(body["log"], json!("[ERROR] decode failed at <ip>"));
    assert_eq!(body["errors"][0]["message"], json!("a reply failed its schema"));
    assert_eq!(f.reports.pending(), json!({"crashes": [], "errors": 0}));
    assert_eq!(preview_and_send(f.reports, &crash_request(IPS_ID)), Err(format!("No crash report {IPS_ID} is waiting")));
}

/// What "Send" sends is the preview the user saw, byte for byte, never one built again later.
#[test]
fn a_report_is_sent_exactly_as_it_was_shown() {
    let f = Fixture::new(FakeSender::default());
    f.log("[INFO] before the preview\n");
    let request = ReportRequest { kind: RequestKind::Manual, crash_id: None, description: Some("froze".into()) };
    // Never shown: not sent.
    assert_eq!(f.reports.send(&request, "{}"), Err("the report changed since it was shown; look at it again".into()));
    let shown = f.reports.preview(&request).expect("preview");
    // Logged and queued while the dialog was open: not in what's sent.
    f.log("[INFO] before the preview\n[INFO] Pairing with Neighbours PS5 at 10.0.0.9\n");
    f.reports.errors.record("webview", "after the preview", "t".into());
    // Another description, or a payload that isn't the one shown: refused.
    let other = ReportRequest { description: Some("froze twice".into()), ..request.clone() };
    assert!(f.reports.send(&other, &shown).is_err());
    assert!(f.reports.send(&request, &format!("{shown} ")).is_err());
    assert_eq!(f.reports.send(&request, &shown), Ok("id-1".into()));
    assert_eq!(f.sender.sent.lock().expect("sent")[0].1, shown);
    assert!(!shown.contains("Pairing") && !shown.contains("after the preview"));
    // Once: a second send needs a new look.
    assert!(f.reports.send(&request, &shown).is_err());
    assert_eq!(f.reports.pending()["errors"], json!(1));
    // A crash sent in the background after it was shown isn't sent again.
    let g = with_pending_crash(FakeSender::default());
    let shown = g.reports.preview(&crash_request(IPS_ID)).expect("preview");
    g.reports.dismiss(IPS_ID).expect("dismiss");
    assert_eq!(g.reports.send(&crash_request(IPS_ID), &shown), Err(format!("No crash report {IPS_ID} is waiting")));
    assert!(g.sender.bodies().is_empty());
}

#[test]
fn only_the_newest_previews_are_kept() {
    let f = Fixture::new(FakeSender::default());
    f.log(&format!("{}\n", "l".repeat(1000)).repeat(200));
    let request = |n: usize| ReportRequest { kind: RequestKind::Manual, crash_id: None, description: Some(format!("report {n}")) };
    let shown: Vec<String> = (0..60).map(|n| f.reports.preview(&request(n)).expect("preview")).collect();
    assert!(shown[0].len() * 60 > PREVIEWS_KEPT);
    assert!(f.reports.send(&request(0), &shown[0]).is_err());
    assert_eq!(f.reports.send(&request(59), &shown[59]), Ok("id-1".into()));
}

#[test]
fn a_failed_send_keeps_the_crash_and_the_errors() {
    let f = with_pending_crash(FakeSender::failing("couldn't reach the server"));
    f.reports.errors.record("webview", "broken", "t".into());
    assert_eq!(preview_and_send(f.reports, &crash_request(IPS_ID)), Err("couldn't reach the server".into()));
    assert_eq!(f.reports.pending()["crashes"].as_array().map(Vec::len), Some(1));
    assert_eq!(f.reports.pending()["errors"], json!(1));
}

/// A send that failed (no network) can be tried again with the report as it was shown; sent, it's sent once.
#[test]
fn a_report_that_failed_to_send_can_be_sent_again() {
    let f = with_pending_crash(FakeSender::replying([Err(SendError::again("couldn't reach the server"))]));
    f.reports.errors.record("webview", "broken", "t".into());
    let shown = f.reports.preview(&crash_request(IPS_ID)).expect("preview");
    assert_eq!(f.reports.send(&crash_request(IPS_ID), &shown), Err("couldn't reach the server".into()));
    assert_eq!(f.reports.send(&crash_request(IPS_ID), &shown), Ok("id-2".into()));
    assert_eq!(f.sender.sent.lock().expect("sent")[1].1, shown);
    assert_eq!(f.reports.pending(), json!({"crashes": [], "errors": 0}));
    assert_eq!(f.reports.send(&crash_request(IPS_ID), &shown), Err("the report changed since it was shown; look at it again".into()));
}

/// Crashes sent together (the launch prompt) carry the queued errors once, in the newest; what was counted after
/// they were shown stays queued for the next report.
#[test]
fn crashes_sent_together_carry_the_queued_errors_once() {
    let f = with_pending_crash(FakeSender::default());
    let pending_dir = f.reports.paths.dir.join("pending");
    let newer = "PlayFX-2026-12-18-112234";
    std::fs::copy(pending_dir.join(format!("{IPS_ID}.json")), pending_dir.join(format!("{newer}.json"))).expect("second crash");
    for _ in 0..3 {
        f.reports.errors.record("webview", "broken", "t1".into());
    }
    let newer_shown = f.reports.preview(&crash_request(newer)).expect("preview");
    let older_shown = f.reports.preview(&crash_request(IPS_ID)).expect("preview");
    f.reports.errors.record("webview", "broken", "t2".into());
    f.reports.errors.record("webview", "broken", "t2".into());
    assert_eq!(f.reports.send(&crash_request(newer), &newer_shown), Ok("id-1".into()));
    assert_eq!(f.reports.send(&crash_request(IPS_ID), &older_shown), Ok("id-2".into()));
    let bodies = f.sender.bodies();
    assert_eq!(bodies[0]["errors"].as_array().map(|e| e.iter().map(|e| e["count"].clone()).collect::<Vec<_>>()), Some(vec![json!(3)]));
    assert_eq!(bodies[1]["errors"], json!([]));
    assert_eq!(f.reports.errors.entries().iter().map(|e| e.count).collect::<Vec<_>>(), [2]);
}

/// A manual report shown while the automatic mode sends the same errors: they're taken out of the queue once, and
/// those counted since stay.
#[test]
fn a_report_shown_and_an_automatic_one_take_the_same_errors_out_once() {
    let f = Fixture::new(FakeSender::default());
    for _ in 0..3 {
        f.reports.errors.record("webview", "broken", "t1".into());
    }
    let manual = ReportRequest { kind: RequestKind::Manual, crash_id: None, description: Some("froze".into()) };
    let shown = f.reports.preview(&manual).expect("preview");
    f.reports.configure(ReportSettings { auto: true, redact: vec![] });
    f.reports.tick(Instant::now(), false);
    assert_eq!(f.sender.bodies()[0]["kind"], json!("error"));
    f.reports.errors.record("webview", "broken", "t2".into());
    f.reports.errors.record("webview", "broken", "t2".into());
    assert_eq!(f.reports.send(&manual, &shown), Ok("id-2".into()));
    assert_eq!(f.reports.errors.entries().iter().map(|e| e.count).collect::<Vec<_>>(), [2]);
}

#[test]
fn manual_reports_carry_the_description_and_the_log() {
    let f = Fixture::new(FakeSender::default());
    f.log("[INFO] streaming from Living Room at 10.0.0.2\n");
    f.reports.configure(ReportSettings { auto: false, redact: vec!["living room".into()] });
    let request = ReportRequest { kind: RequestKind::Manual, crash_id: None, description: Some("It froze in the Living Room".into()) };
    assert_eq!(preview_and_send(f.reports, &request), Ok("id-1".into()));
    let body = &f.sender.bodies()[0];
    assert_eq!(body["description"], json!("It froze in the <redacted>"));
    assert_eq!(body["log"], json!("[INFO] streaming from <redacted> at <ip>"));
    assert_eq!(body["errors"], json!([]));
}

#[test]
fn crash_ids_reach_nothing_outside_pending() {
    let f = with_pending_crash(FakeSender::default());
    for bad in ["", "../state", ".hidden", "a/b", "x y"] {
        assert!(f.reports.build(&crash_request(bad)).is_err(), "{bad}");
        assert!(f.reports.dismiss(bad).is_err(), "{bad}");
    }
    assert_eq!(
        f.reports.build(&ReportRequest { kind: RequestKind::Crash, crash_id: None, description: None }),
        Err("A crash report needs the crash's id".into())
    );
    // A pending file that can't be read says so.
    std::fs::write(f.reports.paths.dir.join("pending/broken.json"), "{").expect("broken");
    assert!(f.reports.build(&crash_request("broken")).is_err_and(|e| !e.contains("waiting")));
    // Dismissed: gone; twice is fine.
    assert_eq!(f.reports.dismiss(IPS_ID), Ok(()));
    assert_eq!(f.reports.dismiss(IPS_ID), Ok(()));
    assert_eq!(f.reports.pending()["crashes"], json!([]));
    // An unusable endpoint: nothing is sent.
    let mut unusable = Fixture::new(FakeSender::default());
    let reports = Reports::new(
        unusable.reports.paths.clone(),
        unusable.reports.errors,
        unusable.sender,
        Err("PLAYFX_REPORTS_ENDPOINT must be an https URL".into()),
        app_info(),
        vec![],
    );
    unusable.reports = Box::leak(Box::new(reports));
    let manual = ReportRequest { kind: RequestKind::Manual, crash_id: None, description: None };
    assert_eq!(preview_and_send(unusable.reports, &manual), Err("PLAYFX_REPORTS_ENDPOINT must be an https URL".into()));
    assert!(unusable.sender.sent.lock().expect("sent").is_empty());
}

#[test]
fn the_automatic_mode_sends_crashes_then_errors_every_five_minutes() {
    let f = with_pending_crash(FakeSender::default());
    f.reports.errors.open(f.reports.paths.dir.join("errors.json")).expect("open");
    f.reports.errors.record("webview", "broken", "2026-12-18T10:00:00Z".into());
    let start = Instant::now();
    // Off: nothing goes, but the queue is saved.
    f.reports.tick(start, false);
    assert!(f.sender.bodies().is_empty());
    assert!(f.reports.paths.dir.join("errors.json").exists());
    // On, but playing: nothing yet.
    f.reports.configure(ReportSettings { auto: true, redact: vec![] });
    f.reports.tick(start, true);
    assert!(f.sender.bodies().is_empty());
    // The crash (carrying the queued error), then nothing else is queued.
    f.reports.tick(start, false);
    let kinds: Vec<Value> = f.sender.bodies().iter().map(|b| b["kind"].clone()).collect();
    assert_eq!(kinds, [json!("crash")]);
    // A new error: sent at once (none sent yet), then the next waits five minutes.
    f.reports.errors.record("webview", "broken again 2", "2026-12-18T10:01:00Z".into());
    f.reports.tick(start, false);
    f.reports.errors.record("streamcore::video", "decode failed", "2026-12-18T10:02:00Z".into());
    f.reports.tick(start + Duration::from_secs(60), false);
    assert_eq!(f.sender.bodies().len(), 2);
    assert_eq!(f.sender.bodies()[1]["kind"], json!("error"));
    f.reports.tick(start + AUTO_EVERY, false);
    let bodies = f.sender.bodies();
    assert_eq!(bodies.len(), 3);
    assert_eq!(bodies[2]["errors"][0]["source"], json!("streamcore::video"));
    assert_eq!(f.reports.pending(), json!({"crashes": [], "errors": 0}));
}

/// A crash that fails (the server is down) holds back neither the newer crashes nor the queued errors.
#[test]
fn the_automatic_mode_sends_past_a_crash_that_fails() {
    let sender = FakeSender::replying([Err(SendError::again("the server had a problem (500)")), Ok("crash-2".into()), Ok("errors".into())]);
    let f = with_pending_crash(sender);
    let pending_dir = f.reports.paths.dir.join("pending");
    let newer = "PlayFX-2026-12-18-112234";
    std::fs::copy(pending_dir.join(format!("{IPS_ID}.json")), pending_dir.join(format!("{newer}.json"))).expect("second crash");
    f.reports.errors.record("webview", "broken", "t".into());
    f.reports.configure(ReportSettings { auto: true, redact: vec![] });
    let start = Instant::now();
    f.reports.tick(start, false);
    let kinds: Vec<Value> = f.sender.bodies().iter().map(|b| b["kind"].clone()).collect();
    // The newer crash carried the queued error.
    assert_eq!(kinds, [json!("crash"), json!("crash")]);
    let left: Vec<String> = f.reports.pending_crashes().into_iter().map(|(id, _)| id).collect();
    assert_eq!(left, [IPS_ID]);
    // The one that failed waits five minutes.
    f.reports.tick(start + Duration::from_secs(10), false);
    assert_eq!(f.sender.bodies().len(), 2);
    f.reports.tick(start + AUTO_EVERY, false);
    assert_eq!(f.sender.bodies().len(), 3);
    assert!(f.reports.pending_crashes().is_empty());
}

/// What the server refuses for good (a 4xx but 408 and 429) isn't sent again every five minutes: the crash is
/// dismissed, the errors dropped.
#[test]
fn the_automatic_mode_gives_up_on_a_report_the_server_refuses_for_good() {
    let sender = FakeSender::replying([
        Err(SendError::refused("the server refused it (400: bad schema)")),
        Err(SendError::refused("the report is too large")),
    ]);
    let f = with_pending_crash(sender);
    f.reports.errors.record("webview", "broken", "t".into());
    f.reports.configure(ReportSettings { auto: true, redact: vec![] });
    let start = Instant::now();
    f.reports.tick(start, false);
    let kinds: Vec<Value> = f.sender.bodies().iter().map(|b| b["kind"].clone()).collect();
    assert_eq!(kinds, [json!("crash"), json!("error")]);
    assert_eq!(f.reports.pending(), json!({"crashes": [], "errors": 0}));
    f.reports.tick(start + AUTO_EVERY, false);
    assert_eq!(f.sender.bodies().len(), 2);
}

#[test]
fn the_automatic_mode_waits_after_a_failure() {
    let f = with_pending_crash(FakeSender::failing("the server had a problem (500)"));
    f.reports.errors.record("webview", "broken", "t".into());
    f.reports.configure(ReportSettings { auto: true, redact: vec![] });
    let start = Instant::now();
    // The crash fails; the errors still have their turn, and fail too.
    f.reports.tick(start, false);
    let kinds: Vec<Value> = f.sender.bodies().iter().map(|b| b["kind"].clone()).collect();
    assert_eq!(kinds, [json!("crash"), json!("error")]);
    // Both wait.
    f.reports.tick(start + Duration::from_secs(10), false);
    f.reports.tick(start + Duration::from_secs(20), false);
    assert_eq!(f.sender.bodies().len(), 2);
    // Turned off and on again: what's waiting goes at once.
    f.reports.configure(ReportSettings { auto: false, redact: vec![] });
    f.reports.configure(ReportSettings { auto: true, redact: vec![] });
    f.reports.tick(start + Duration::from_secs(30), false);
    assert_eq!(f.sender.bodies().len(), 4);
    assert_eq!(f.reports.pending()["crashes"].as_array().map(Vec::len), Some(1));
}

/// A crash, a manual and an error report through the real HTTP sender to a local Worker: run `wrangler dev --local`
/// in the playfx-reports repo, then `PLAYFX_REPORTS_ENDPOINT=http://127.0.0.1:8787/v1/reports cargo test --lib -- --ignored
/// sends_one_of_each_kind`.
#[test]
#[ignore = "needs a local Worker (wrangler dev) at PLAYFX_REPORTS_ENDPOINT"]
fn sends_one_of_each_kind_to_a_local_worker() {
    let url = std::env::var(ENDPOINT_ENV).expect("PLAYFX_REPORTS_ENDPOINT");
    let dir = TempDir::new();
    let paths = Paths { dir: dir.path("data/reports"), log: dir.path("playfx.log"), crashes: dir.path("crashes"), source: CrashSource::Ips };
    std::fs::create_dir_all(&paths.crashes).expect("crashes");
    let sender: &'static HttpSender = Box::leak(Box::new(HttpSender { timeout: SEND_TIMEOUT }));
    let queue: &'static ErrorQueue = Box::leak(Box::default());
    let reports = Reports::new(paths, queue, sender, endpoint(Some(&url)), app_info(), vec![]);
    reports.scan().expect("first look");
    std::fs::write(&reports.paths.log, "[ERROR] decode failed\n").expect("log");
    std::fs::write(reports.paths.crashes.join(format!("{IPS_ID}.ips")), IPS).expect("crash file");
    assert_eq!(reports.scan(), Ok(vec![IPS_ID.to_string()]));
    let crash = preview_and_send(&reports, &crash_request(IPS_ID)).expect("crash sent");
    let manual = ReportRequest { kind: RequestKind::Manual, crash_id: None, description: Some("End-to-end check".into()) };
    let manual = preview_and_send(&reports, &manual).expect("manual sent");
    println!("crash {crash}\nmanual {manual}");
    // The error report goes from the automatic mode; the queue empties only when the Worker took it.
    queue.record("streamcore::video", "decode failed: frame 12", "2026-12-18T10:20:00Z".into());
    reports.configure(ReportSettings { auto: true, redact: vec![] });
    reports.tick(Instant::now(), false);
    assert_eq!(reports.pending(), json!({"crashes": [], "errors": 0}));
}

/// Every console the UI or the native side named stays out of reports: paired or not, forgotten or not, and
/// from one launch to the next.
#[test]
fn consoles_once_named_stay_out_of_reports() {
    let f = Fixture::new(FakeSender::default());
    f.reports.configure(ReportSettings { auto: false, redact: vec!["Living Room".into(), "A1B2C3D4E5F6".into()] });
    // Forgotten: the UI's list no longer has it.
    f.reports.configure(ReportSettings { auto: false, redact: vec![] });
    // The PSN list and discovery, paired or not.
    f.reports.remember_consoles(&json!([{"name": "Alex's PS5", "duid": "000000070040008800aabbccddeeff00112233445566778899", "remotePlay": true}]));
    f.reports.remember_consoles(&json!([{"address": "10.0.0.9", "name": "Neighbours PS4", "hostId": "0123456789AB", "systemVersion": "1"}]));
    f.reports.remember_consoles(&json!({"nickname": "PS5-123", "mac": "1c98c1234567", "registKey": "secret"}));
    f.log(
        "Paired with Living Room\nPSN lists 1 PS5(s): Alex's PS5 (000000070040008800aabbccddeeff00112233445566778899)\n\
         Discovery: Neighbours PS4 at 10.0.0.9\nRegistered PS5-123\n",
    );
    let request = ReportRequest { kind: RequestKind::Manual, crash_id: None, description: None };
    let body = f.reports.preview(&request).expect("preview");
    for name in ["Living Room", "Alex's PS5", "000000070040", "Neighbours", "PS5-123"] {
        assert!(!body.contains(name), "{name} in {body}");
    }
    // Kept for the next launch; nothing secret among them.
    let saved = std::fs::read_to_string(f.reports.paths.dir.join("names.json")).expect("names");
    assert!(saved.contains("Neighbours PS4") && !saved.contains("secret") && !saved.contains("10.0.0.9"), "{saved}");
    let next = Reports::new(f.reports.paths.clone(), f.reports.errors, f.sender, Ok("http://127.0.0.1:9/v1/reports".parse().expect("url")), app_info(), vec![]);
    next.load_known();
    assert!(!next.preview(&request).expect("preview").contains("Alex's PS5"));
    // The most recent ones are kept.
    let many: Vec<String> = (0..KNOWN_KEPT + 5).map(|n| format!("console {n}")).collect();
    f.reports.remember(&many);
    let saved: Vec<String> = serde_json::from_str(&std::fs::read_to_string(f.reports.paths.dir.join("names.json")).expect("names")).expect("json");
    assert_eq!(saved.len(), KNOWN_KEPT);
    assert_eq!(saved.last().map(String::as_str), Some(format!("console {}", KNOWN_KEPT + 4).as_str()));
    // Without the reports set up (tests, early launch), a reply goes through untouched.
    let app = mock(FakeCore::default().leak());
    remember_consoles(app.handle(), &json!([{"name": "x"}]));
}

#[test]
fn the_mac_is_described_without_naming_it() {
    assert_eq!(arch_name("aarch64"), "arm64");
    assert_eq!(arch_name("x86_64"), "x86_64");
    let model = hw_model();
    assert!(model.is_empty() || model.chars().all(|c| c.is_ascii_alphanumeric() || c == ','), "{model}");
    let names = mac_names();
    assert!(!names.is_empty());
    // The account's name is among them, so the home folder's name goes even outside /Users.
    let user = std::env::var("USER").unwrap_or_default();
    assert!(user.is_empty() || names.contains(&user), "{names:?}");
}

// The commands, through the IPC layer and the real ACL, with the argument names the UI sends.

#[test]
fn the_commands_work_through_ipc_with_the_uis_arguments() {
    let f = with_pending_crash(FakeSender::default());
    let app = mock_with_acl(FakeCore::default().leak());
    app.manage(ReportsHandle(f.reports));
    let ok = |cmd: &str, args: Value| -> Value {
        let reply = invoke(&app, cmd, args);
        assert!(reply.is_ok(), "{cmd}: {reply:?}");
        reply.unwrap_or_default()
    };
    assert_eq!(ok("reports_configure", json!({"settings": {"auto": false, "redact": ["Living Room"]}})), Value::Null);
    assert_eq!(ok("reports_pending", json!({}))["crashes"][0]["id"], json!(IPS_ID));
    let preview = ok("report_preview", json!({"request": {"kind": "crash", "crashId": IPS_ID}}));
    let payload: Value = serde_json::from_str(preview["payload"].as_str().expect("payload")).expect("json");
    assert_eq!(payload["kind"], json!("crash"));
    let manual = ok("report_preview", json!({"request": {"kind": "manual", "description": "froze"}}));
    assert!(manual["payload"].as_str().is_some_and(|p| p.contains("\"description\": \"froze\"")));
    let shown = manual["payload"].clone();
    assert_eq!(ok("report_send", json!({"request": {"kind": "manual", "description": "froze"}, "payload": shown})), json!({"id": "id-1"}));
    assert_eq!(ok("report_dismiss", json!({"crashId": IPS_ID})), Value::Null);
    assert_eq!(ok("reports_pending", json!({})), json!({"crashes": [], "errors": 0}));
    assert_eq!(
        invoke(&app, "report_send", json!({"request": {"kind": "crash", "crashId": IPS_ID}, "payload": preview["payload"]})),
        Err(json!(format!("Couldn't send the report: No crash report {IPS_ID} is waiting")))
    );
    assert!(invoke(&app, "report_preview", json!({"request": {"kind": "error"}})).is_err());
}

#[test]
fn the_commands_reach_the_service() {
    let f = Fixture::new(FakeSender::failing("couldn't reach the server"));
    let app = mock(FakeCore::default().leak());
    app.manage(ReportsHandle(f.reports));
    let handle = || app.handle().clone();
    assert_eq!(run(reports_configure(handle(), ReportSettings { auto: false, redact: vec![] })), Ok(()));
    assert_eq!(run(reports_pending(handle())), Ok(json!({"crashes": [], "errors": 0})));
    let manual = ReportRequest { kind: RequestKind::Manual, crash_id: None, description: None };
    let shown = run(report_preview(handle(), manual.clone())).expect("preview")["payload"].as_str().map(str::to_string).expect("payload");
    assert_eq!(run(report_send(handle(), manual, shown)), Err("Couldn't send the report: couldn't reach the server".into()));
    assert_eq!(run(report_dismiss(handle(), "nothing".into())), Ok(()));
}

#[test]
fn starting_finds_crashes_manages_the_service_and_saves_on_exit() {
    let f = with_pending_crash(FakeSender::default());
    // A second launch: the queue file is read, the crash already pending.
    std::fs::write(f.reports.paths.dir.join("errors.json"), "{").expect("unreadable queue");
    let app = mock(FakeCore::default().leak());
    start(app.handle(), f.reports);
    assert_eq!(app.state::<ReportsHandle>().0.pending()["crashes"][0]["id"], json!(IPS_ID));
    std::fs::write(f.reports.paths.dir.join("errors.json"), "[]").expect("readable queue");
    f.reports.errors.open(f.reports.paths.dir.join("errors.json")).expect("open");
    f.reports.errors.record("webview", "at exit", "t".into());
    crate::on_run_event(app.handle(), tauri::RunEvent::Exit);
    let saved = std::fs::read_to_string(f.reports.paths.dir.join("errors.json")).expect("saved");
    assert!(saved.contains("at exit"), "{saved}");
}

/// Puts a reports service on test folders behind `app`'s commands (for the IPC contract test in commands.rs); the
/// folders go when the returned value does.
pub(super) fn managed(app: &tauri::App<tauri::test::MockRuntime>) -> impl Drop {
    let f = Fixture::new(FakeSender::default());
    app.manage(ReportsHandle(f.reports));
    f.dir
}

/// `managed`, with MetricKit's inbox as the crash source (the App Store edition).
#[cfg(feature = "appstore")]
pub(super) fn managed_inbox(app: &tauri::App<tauri::test::MockRuntime>) -> impl Drop {
    let f = Fixture::inbox(FakeSender::default());
    app.manage(ReportsHandle(f.reports));
    f.dir
}

/// Names too many or too long for one pattern never stop the scrubber: past the pattern's size limit each name is
/// matched in turn (ASCII case ignored), and a name over MAX_NAME characters (a bogus console reply) is left out.
#[test]
fn names_past_the_pattern_limit_are_still_taken_out() {
    let many: Vec<String> = (0..1000).map(|i| format!("{i:03}-{}", "x".repeat(250))).collect();
    let line = format!("found {} and Living Room", many[999]);
    for s in [Scrubber::new(many.iter().chain([&"Living Room".to_string()])), Scrubber::with_size_limit(many.iter().chain([&"Living Room".to_string()]), 1)] {
        assert_eq!(s.scrub(&line), "found <redacted> and <redacted>");
        assert_eq!(s.scrub("LIVING ROOM, living room"), "<redacted>, <redacted>");
    }
    let tiny = Scrubber::with_size_limit(["Café PS5", "Living Room"], 1);
    assert_eq!(tiny.scrub("café ps5 in the living ROOM"), "<redacted> in the <redacted>");
    let long = "y".repeat(MAX_NAME + 1);
    assert_eq!(Scrubber::new([long.as_str()]).scrub(&long), long);
}

// MetricKit (the App Store edition).

/// A crash diagnostic as StreamCore writes it into the inbox (hand-written after Apple's MXCrashDiagnostic JSON;
/// everything a report must never carry is marked FORBIDDEN, or sits under /Users/jappleseed).
const METRICKIT: &str = include_str!("fixtures/metrickit-crash.json");
const MX_ID: &str = "mx-20261218T102233-0123456789ab";
const MX_SIGNATURE: &str = "EXC_BAD_ACCESS SIGSEGV · psrp-desktop+0x1a2b3c · psrp-desktop+0xbadf0 · VideoToolbox+0x14000";

#[test]
fn a_metrickit_crash_reads_as_an_ips_one_does() {
    let crash = parse_metrickit(METRICKIT).expect("crash");
    assert_eq!(crash.signature, MX_SIGNATURE);
    assert_eq!(crash.at, "2026-12-18T10:22:33Z");
    assert_eq!(
        crash.exception,
        Exception { kind: "EXC_BAD_ACCESS".into(), signal: "SIGSEGV".into(), codes: "0x0000000000000000".into(), subtype: None }
    );
    assert_eq!(crash.termination.as_deref(), Some("Namespace SIGNAL, Code 11 Segmentation fault: 11"));
    assert_eq!(crash.asi, ["*** -[NSArray objectAtIndex:]: index 3 beyond bounds [0 .. 2] in /Users/jappleseed/Movies"]);
    assert_eq!(crash.faulting_thread, 1);
    assert_eq!(crash.threads.iter().map(|t| (t.id, t.crashed, t.frames.len())).collect::<Vec<_>>(), [(0, false, 2), (1, true, 4), (2, false, 0)]);
    // Each frame names its image (distinct by UUID, first seen first) and its offset in it.
    let frames: Vec<(Option<u64>, u64)> = crash.threads[1].frames.iter().map(|f| (f.image, f.offset)).collect();
    assert_eq!(frames, [(Some(1), 0x1a2b3c), (Some(1), 0xbadf0), (Some(2), 0x14000), (Some(0), 8192)]);
    assert!(crash.threads.iter().flat_map(|t| &t.frames).all(|f| f.symbol.is_none()));
    assert_eq!(
        crash.images,
        [
            Image { name: "libsystem_kernel.dylib".into(), uuid: "9a1b2c3d-4e5f-6071-8293-a4b5c6d7e8f9".into(), base: 7_516_191_744, size: 0, arch: "arm64e".into() },
            Image { name: "psrp-desktop".into(), uuid: "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0".into(), base: 0xffff_fed8, size: 0, arch: "arm64".into() },
            Image { name: "VideoToolbox".into(), uuid: "11223344-5566-7788-99aa-bbccddeeff00".into(), base: 7_000_000_000, size: 0, arch: "arm64e".into() },
        ]
    );
    // Built into a report, only the whitelisted fields go, scrubbed.
    let contents = Contents { kind: Kind::Crash, description: None, crash: Some(&crash), errors: &[], log: "" };
    let body = build(&app_info(), &contents, &Scrubber::new(["jappleseed"])).body;
    for forbidden in ["FORBIDDEN", "jappleseed", "virtualMemoryRegionInfo", "regionFormat", "bundleIdentifier", "osVersion", "NSRangeException\""] {
        assert!(!body.contains(forbidden), "{forbidden} in {body}");
    }
}

#[test]
fn metrickit_numbers_have_names() {
    let names: Vec<String> = [1, 2, 3, 4, 5, 6, 10, 11, 12, 7].into_iter().map(exception_name).collect();
    assert_eq!(
        names,
        ["EXC_BAD_ACCESS", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_EMULATION", "EXC_SOFTWARE", "EXC_BREAKPOINT", "EXC_CRASH",
         "EXC_RESOURCE", "EXC_GUARD", "EXC_7"]
    );
    let signals: Vec<String> = [4, 5, 6, 8, 9, 10, 11, 12, 15].into_iter().map(signal_name).collect();
    assert_eq!(signals, ["SIGILL", "SIGTRAP", "SIGABRT", "SIGFPE", "SIGKILL", "SIGBUS", "SIGSEGV", "SIGSYS", "SIG15"]);
}

/// Apple documents `offsetIntoBinaryTextSegment` as the offset; some OS versions put the image's load address there.
/// Either way the frame's image base and offset come out the same.
#[test]
fn a_frames_base_and_offset_come_out_right_either_way() {
    assert_eq!(frame_base_and_offset(0x1_001a_2b3c, 0x1a2b3c), (0x1_0000_0000, 0x1a2b3c));
    assert_eq!(frame_base_and_offset(0x1_001a_2b3c, 0x1_0000_0000), (0x1_0000_0000, 0x1a2b3c));
    assert_eq!(frame_base_and_offset(0, 0x40), (0, 0x40));
    assert_eq!(frame_base_and_offset(0x10, 0x40), (0, 0x40));
}

/// A diagnostic built from `stacks` and `meta`.
fn metrickit(stacks: Value, meta: Value) -> String {
    json!({"format": 1, "timeStampEnd": "2026-12-18T10:22:33Z", "diagnostic": {"callStackTree": {"callStacks": stacks}, "diagnosticMetaData": meta}})
        .to_string()
}

/// A chain of `depth` frames in one image, innermost first.
fn chain(depth: u64) -> Value {
    (0..depth).rev().fold(Value::Null, |caller, n| {
        let mut frame = json!({"binaryUUID": "AA-BB", "binaryName": "psrp-desktop", "offsetIntoBinaryTextSegment": 0x100 + n, "address": 0x1_0000_0100_u64 + n});
        if !caller.is_null() {
            frame["subFrames"] = json!([caller]);
        }
        frame
    })
}

#[test]
fn metrickit_diagnostics_missing_parts_still_read_or_say_why() {
    for (bad, why) in [
        ("not json", "unreadable crash diagnostic"),
        (r#"{"format": 2, "diagnostic": {}}"#, "format"),
        (r#"{"format": 1}"#, "no diagnostic"),
        (r#"{"format": 1, "diagnostic": {"diagnosticMetaData": {}}}"#, "no call stacks"),
    ] {
        let error = parse_metrickit(bad).expect_err(bad);
        assert!(error.contains(why), "{bad}: {error}");
    }
    // No metadata, no attributed thread, no time: still a crash, of unknown kind, thread 0 first.
    let bare = json!({"format": 1, "diagnostic": {"callStackTree": {"callStacks": [{"callStackRootFrames": [chain(2)]}]}}}).to_string();
    let crash = parse_metrickit(&bare).expect("crash");
    assert_eq!((crash.exception.kind.as_str(), crash.exception.signal.as_str(), crash.exception.codes.as_str()), ("", "", ""));
    assert_eq!((crash.faulting_thread, crash.termination.clone(), crash.asi.len()), (0, None, 0));
    assert!(crash.at.ends_with('Z'));
    assert_eq!(crash.images[0].arch, "arm64");
    assert_eq!(crash.signature, "psrp-desktop+0x100 · psrp-desktop+0x101");
    // Unknown numbers, a negative exception code, a frame with no image.
    let odd = metrickit(
        json!([{"threadAttributed": true, "callStackRootFrames": [{"offsetIntoBinaryTextSegment": 16, "address": 0}]}]),
        json!({"exceptionType": 99, "signal": 31, "exceptionCode": -1}),
    );
    let crash = parse_metrickit(&odd).expect("crash");
    assert_eq!(crash.exception, Exception { kind: "EXC_99".into(), signal: "SIG31".into(), codes: "0xffffffffffffffff".into(), subtype: None });
    assert_eq!(crash.threads[0].frames, [Frame { image: None, offset: 16, symbol: None }]);
    assert_eq!(crash.signature, "EXC_99 SIG31 · ???+0x10");
}

#[test]
fn metrickit_keeps_every_frame_of_the_crashed_thread_and_thread_0_only() {
    let crash = parse_metrickit(&metrickit(
        json!([
            {"threadAttributed": false, "callStackRootFrames": [chain(30)]},
            {"threadAttributed": false, "callStackRootFrames": [chain(30)]},
            {"threadAttributed": true, "callStackRootFrames": [chain(30)]},
        ]),
        json!({"exceptionType": 10, "signal": 6}),
    ))
    .expect("crash");
    assert_eq!(crash.threads.iter().map(|t| t.frames.len()).collect::<Vec<_>>(), [30, OTHER_THREAD_FRAMES, 30]);
    assert_eq!(crash.faulting_thread, 2);
    // One image, its UUID lower-cased.
    assert_eq!(crash.images.len(), 1);
    assert_eq!(crash.images[0].uuid, "aa-bb");
    assert_eq!(crash.images[0].base, 0x1_0000_0000);
}

impl Fixture {
    fn inbox_file(&self, name: &str, contents: &str) {
        std::fs::write(self.reports.paths.crashes.join(name), contents).expect("inbox file");
    }

    fn inbox_files(&self) -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(&self.reports.paths.crashes)
            .expect("inbox")
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        names.sort();
        names
    }
}

const LAUNCH: &str = "[2026-12-18][11:30:00][INFO][desktop_lib] PlayFX 0.3.0 (e038cd8, App Store) on macOS 27.2 starting";

/// The App Store edition's crashes: each one MetricKit delivered becomes a pending crash (no "first look" rule:
/// MetricKit delivers each once) with the log of the session before this launch, and leaves the inbox.
#[test]
fn metrickit_crashes_are_taken_from_the_inbox() {
    let f = Fixture::inbox(FakeSender::default());
    f.log(&format!(
        "[2026-12-18][11:20:00][INFO][desktop_lib] PlayFX 0.3.0 (e038cd8, App Store) on macOS 27.2 starting\n\
         [2026-12-18][11:22:30][ERROR][streamcore::video] decode failed\n{LAUNCH}\n[2026-12-18][11:30:05][INFO][desktop_lib] after the launch\n"
    ));
    f.inbox_file(&format!("{MX_ID}.json"), METRICKIT);
    // Still being written, not a diagnostic, a name that isn't an id: left alone.
    f.inbox_file("mx-20261218T110000-aaaaaaaaaaaa.json.partial", METRICKIT);
    f.inbox_file("notes.txt", METRICKIT);
    f.inbox_file(".hidden.json", METRICKIT);
    assert_eq!(f.reports.scan(), Ok(vec![MX_ID.to_string()]));
    assert_eq!(f.reports.pending(), json!({"crashes": [{"id": MX_ID, "at": "2026-12-18T10:22:33Z", "signature": MX_SIGNATURE}], "errors": 0}));
    let pending = f.reports.pending_crashes();
    assert_eq!(
        pending[0].1.log,
        "[2026-12-18][11:20:00][INFO][desktop_lib] PlayFX 0.3.0 (e038cd8, App Store) on macOS 27.2 starting\n\
         [2026-12-18][11:22:30][ERROR][streamcore::video] decode failed"
    );
    assert_eq!(f.inbox_files(), [".hidden.json", "mx-20261218T110000-aaaaaaaaaaaa.json.partial", "notes.txt"]);
    // Taken once.
    assert_eq!(f.reports.scan(), Ok(vec![]));
    assert_eq!(state(&f), json!({"seen": []}));
    // Sent like any other crash.
    assert!(preview_and_send(f.reports, &crash_request(MX_ID)).is_ok());
    assert!(f.reports.pending_crashes().is_empty());
}

/// Before this launch's line is written (reports start before StreamCore), the last launch line is the one that
/// received a crash late in its run: its session's log is the one before. With no launch line at all, the log's end.
#[test]
fn a_metrickit_crash_keeps_the_log_before_the_launch_that_received_it() {
    let f = Fixture::inbox(FakeSender::default());
    f.log(&format!("[2026-12-18][11:22:30][ERROR][streamcore::video] decode failed\n{LAUNCH}\n[2026-12-18][11:40:00][INFO][x] late delivery\n"));
    let rotated = f.reports.paths.log.parent().expect("log folder").join("playfx_2026-12-18_11-00-00.log");
    std::fs::write(&rotated, "[2026-12-18][10:00:00][INFO][x] rotated out\n").expect("rotated");
    f.inbox_file(&format!("{MX_ID}.json"), METRICKIT);
    f.reports.scan().expect("scan");
    assert_eq!(f.reports.pending_crashes()[0].1.log, "[2026-12-18][10:00:00][INFO][x] rotated out\n[2026-12-18][11:22:30][ERROR][streamcore::video] decode failed");
    let plain = Fixture::inbox(FakeSender::default());
    plain.log("[INFO] one\n[INFO] two\n");
    plain.inbox_file(&format!("{MX_ID}.json"), METRICKIT);
    plain.reports.scan().expect("scan");
    assert_eq!(plain.reports.pending_crashes()[0].1.log, "[INFO] one\n[INFO] two");
}

/// A diagnostic that can't be read is tried again at the next look, and after READ_TRIES looks dropped from the
/// inbox; one already taken whose file couldn't be removed then isn't taken twice.
#[test]
fn an_unreadable_metrickit_diagnostic_is_tried_then_dropped() {
    let f = Fixture::inbox(FakeSender::default());
    f.inbox_file("mx-bad.json", "{\"format\": 1");
    for look in 1..READ_TRIES {
        assert_eq!(f.reports.scan(), Ok(vec![]));
        assert_eq!(state(&f), json!({"seen": [], "tries": {"mx-bad": look}}));
        assert_eq!(f.inbox_files(), ["mx-bad.json"]);
    }
    assert_eq!(f.reports.scan(), Ok(vec![]));
    assert_eq!(state(&f), json!({"seen": []}));
    assert!(f.inbox_files().is_empty());
    // A diagnostic already taken (its id seen) is removed, not taken again.
    std::fs::write(f.reports.paths.dir.join("state.json"), json!({"seen": [MX_ID]}).to_string()).expect("state");
    f.inbox_file(&format!("{MX_ID}.json"), METRICKIT);
    assert_eq!(f.reports.scan(), Ok(vec![]));
    assert!(f.inbox_files().is_empty() && f.reports.pending_crashes().is_empty());
    // A missing inbox is nothing found; a data folder that can't be written says so.
    std::fs::remove_dir_all(&f.reports.paths.crashes).expect("remove");
    assert_eq!(f.reports.scan(), Ok(vec![]));
    let blocked = Fixture::inbox(FakeSender::default());
    blocked.inbox_file(&format!("{MX_ID}.json"), METRICKIT);
    std::fs::create_dir_all(blocked.dir.path("data")).expect("data");
    std::fs::write(blocked.dir.path("data/reports"), "").expect("file in the way");
    assert!(blocked.reports.scan().is_err());
    assert_eq!(blocked.inbox_files(), [format!("{MX_ID}.json")]);
}

/// The computer name ("Jane's MacBook Pro") comes from SystemConfiguration, as `scutil --get ComputerName` says it.
#[test]
fn the_computer_name_is_left_out_without_starting_a_process() {
    let scutil = std::process::Command::new("scutil").args(["--get", "ComputerName"]).output().expect("scutil");
    let name = String::from_utf8_lossy(&scutil.stdout).trim().to_string();
    assert!(name.is_empty() || mac_names().contains(&name), "{name}: {:?}", mac_names());
}

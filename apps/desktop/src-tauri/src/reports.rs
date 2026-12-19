//! Anonymous crash and error reports (docs/HELP.md › Reports). What's queued: error-level log entries from every
//! source (a `fern` target in `log_plugin`), and PlayFX's crashes: from the .ips files macOS writes (the GitHub
//! edition), or from MetricKit's crash diagnostics, which StreamCore writes into an inbox in the app's container
//! (the App Store edition, sandboxed: the .ips folder is out of its reach). What's sent:
//! a whitelist of them, scrubbed of anything personal, as one JSON body of at most 512 KiB, to PlayFX's own
//! reports server. Never without the user's say: each report is shown and sent by hand, or the user turns on
//! "Send reports automatically". The network sits behind [`Sender`], so everything else is tested with a fake;
//! [`HttpSender`] is the thin adapter over reqwest.
//!
//! This module never logs at error level: its entries would queue themselves. Its own failures are warnings.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use regex::{Captures, Regex};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tauri::{AppHandle, Manager, Runtime, Url};

use crate::{blocking, error_text};

/// Where reports go: the reports Worker (its code is private, in the playfx-reports repo).
pub const REPORTS_URL: &str = "https://playfx-reports.blankhexadecimal.com/v1/reports";

/// Points the reports somewhere else (`wrangler dev`, for testing): an https URL, or http on this Mac.
pub const ENDPOINT_ENV: &str = "PLAYFX_REPORTS_ENDPOINT";

/// The app's bundle identifier, as the .ips header names it.
pub const BUNDLE_ID: &str = "dev.deblanco.playfx";

/// The largest body the server takes.
pub const MAX_BODY: usize = 512 * 1024;
/// Queued errors kept (the least recently seen goes first).
pub const MAX_ERRORS: usize = 100;
/// An error's message, cut to this many characters.
pub const MAX_MESSAGE: usize = 1000;
/// A manual report's description, cut to this many characters.
pub const MAX_DESCRIPTION: usize = 4000;
/// Log lines in a crash or manual report, and in an error report.
pub const LOG_LINES: usize = 200;
pub const ERROR_LOG_LINES: usize = 50;
/// Frames kept of each thread other than the crashed one and thread 0.
pub const OTHER_THREAD_FRAMES: usize = 20;
/// How long a send may take.
pub const SEND_TIMEOUT: Duration = Duration::from_secs(15);
/// In the automatic mode, queued errors go at most this often (and a failed send waits this long).
pub const AUTO_EVERY: Duration = Duration::from_secs(5 * 60);
/// Previews kept for sending (the newest), in bytes.
pub const PREVIEWS_KEPT: usize = 8 * 1024 * 1024;
/// After launch, crash reports are looked for again this long after (macOS may still be writing the last one).
pub const RESCANS: [Duration; 2] = [Duration::from_secs(30), Duration::from_secs(120)];
/// Times an .ips that can't be read (macOS still writing it) is read again before it's skipped for good.
pub const READ_TRIES: u32 = 3;
/// Console names and IDs remembered for scrubbing (the most recently seen).
pub const KNOWN_KEPT: usize = 1000;

const REDACTED: &str = "<redacted>";

// Time, without a date crate: seconds since 1970 ⇄ the civil calendar (proleptic Gregorian, UTC).

fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = year.div_euclid(400);
    let year_of_era = year - era * 400;
    let day_of_year = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
    era * 146_097 + year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year - 719_468
}

fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let days = days + 719_468;
    let era = days.div_euclid(146_097);
    let day_of_era = days - era * 146_097;
    let year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let shifted = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * shifted + 2) / 5 + 1;
    let month = if shifted < 10 { shifted + 3 } else { shifted - 9 };
    (year_of_era + era * 400 + i64::from(month <= 2), month, day)
}

/// Seconds since 1970 as ISO-8601 UTC: "2026-12-18T10:22:33Z".
pub fn iso_utc(seconds: i64) -> String {
    let (days, rest) = (seconds.div_euclid(86_400), seconds.rem_euclid(86_400));
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z", rest / 3600, rest % 3600 / 60, rest % 60)
}

/// Now, as ISO-8601 UTC.
pub fn now_iso() -> String {
    iso_utc(SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64))
}

/// An .ips time ("2026-12-18 11:22:33.00 +0100") as ISO-8601 UTC ("2026-12-18T10:22:33Z").
pub fn ips_time(text: &str) -> Option<String> {
    let mut parts = text.split_whitespace();
    let (date, time, zone) = (parts.next()?, parts.next()?, parts.next()?);
    let number = |text: &str| text.parse::<i64>().ok();
    let date: Vec<i64> = date.split('-').map(number).collect::<Option<_>>()?;
    let time: Vec<i64> = time.split('.').next()?.split(':').map(number).collect::<Option<_>>()?;
    let ([year, month, day], [hour, minute, second]) = (<[i64; 3]>::try_from(date).ok()?, <[i64; 3]>::try_from(time).ok()?);
    let sign = match zone.as_bytes() {
        [b'+', ..] => 1,
        [b'-', ..] => -1,
        _ => return None,
    };
    let offset = zone.get(1..).filter(|digits| digits.len() == 4 && digits.bytes().all(|b| b.is_ascii_digit()))?;
    let offset = (number(&offset[..2])? * 60 + number(&offset[2..])?) * 60;
    let valid = (1..=12).contains(&month) && (1..=31).contains(&day) && hour < 24 && minute < 60 && second < 61;
    valid.then(|| iso_utc(days_from_civil(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second - sign * offset))
}

// The error queue.

/// An error-level log entry, queued for the next report: the same (source, message shape) counted once.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ErrorEntry {
    /// When it was last seen.
    pub at: String,
    pub source: String,
    pub message: String,
    pub count: u32,
}

/// A message's shape, for counting the same error once: quoted strings, hex and numbers stand for any.
pub fn normalize(message: &str) -> String {
    static QUOTED: LazyLock<Regex> = LazyLock::new(|| re(r#""[^"]*""#));
    static NUMBER: LazyLock<Regex> = LazyLock::new(|| re(r"(?i)\b0x[0-9a-f]+\b|\b[0-9a-f]*[0-9][0-9a-f]*\b|[0-9]+"));
    NUMBER.replace_all(&QUOTED.replace_all(message, "\"…\""), "#").into_owned()
}

/// Where an entry came from: its log target, the web UI's without the script location it may carry.
pub fn source_of(target: &str) -> &str {
    if target.starts_with("webview") { "webview" } else { target }
}

/// The text of a record as the log plugin hands it to its targets ("<date>[<LEVEL>][<target>] <message>", or target
/// first with the plugin's default format): the message alone.
pub fn message_of<'a>(formatted: &'a str, target: &str, level: log::Level) -> &'a str {
    [format!("[{level}][{target}] "), format!("[{target}][{level}] ")]
        .iter()
        .find_map(|prefix| formatted.find(prefix.as_str()).map(|at| &formatted[at + prefix.len()..]))
        .unwrap_or(formatted)
}

/// A queued entry, with its message's shape (worked out once, when it's recorded), and which occurrences of it
/// reports took out: its `entry.count` is `recorded - cleared`.
struct Queued {
    entry: ErrorEntry,
    shape: String,
    /// This entry's own number (an entry dropped and seen again is a new one).
    id: u64,
    recorded: u64,
    cleared: u64,
}

/// Which occurrences of a queued error a report carries: those of the entry `id` recorded up to `upto`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Carried {
    id: u64,
    upto: u64,
}

#[derive(Default)]
struct Queue {
    entries: Vec<Queued>,
    /// The next entry's number.
    next_id: u64,
    path: Option<PathBuf>,
    /// Changes so far, and how many of them are in the file.
    changes: u64,
    saved: u64,
}

/// The queued errors: recorded from the logger (in memory only, never blocking on the disk), saved to
/// `errors.json` by the background loop and on exit.
#[derive(Default)]
pub struct ErrorQueue {
    queue: Mutex<Queue>,
    /// One save at a time, so an older copy never lands after a newer one.
    saving: Mutex<()>,
}

/// The app's queue, which the log target records into.
pub static ERRORS: LazyLock<ErrorQueue> = LazyLock::new(ErrorQueue::default);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Called from the logger: a panic elsewhere must not stop it.
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

impl Queue {
    fn push(&mut self, entry: ErrorEntry, shape: String) {
        self.next_id += 1;
        let recorded = u64::from(entry.count);
        self.entries.push(Queued { entry, shape, id: self.next_id, recorded, cleared: 0 });
    }
}

impl ErrorQueue {
    /// Counts an error: once per (source, message shape), the least recently seen dropped past [`MAX_ERRORS`].
    pub fn record(&self, source: &str, message: &str, at: String) {
        let message: String = message.chars().take(2 * MAX_MESSAGE).collect();
        let shape = normalize(&message);
        let mut queue = lock(&self.queue);
        queue.changes += 1;
        if let Some(queued) = queue.entries.iter_mut().find(|q| q.entry.source == source && q.shape == shape) {
            queued.entry.count = queued.entry.count.saturating_add(1);
            queued.recorded += 1;
            queued.entry.at = at;
            return;
        }
        if queue.entries.len() >= MAX_ERRORS
            && let Some(oldest) = queue.entries.iter().enumerate().min_by(|a, b| a.1.entry.at.cmp(&b.1.entry.at)).map(|(i, _)| i)
        {
            queue.entries.remove(oldest);
        }
        queue.push(ErrorEntry { at, source: source.into(), message, count: 1 }, shape);
    }

    /// A log record, as the log target passes it. The reports module's own entries are never queued.
    pub fn record_log(&self, target: &str, level: log::Level, formatted: &str) {
        if level == log::Level::Error && !target.starts_with(module_path!()) {
            self.record(source_of(target), message_of(formatted, target, level), now_iso());
        }
    }

    /// Keeps the queue in `path` from now on: what's there is loaded, and what was recorded before (during launch)
    /// counted into it. A file that can't be read is started again empty (the next save replaces it); the error
    /// says why.
    pub fn open(&self, path: PathBuf) -> Result<(), String> {
        let (saved, unreadable): (Vec<ErrorEntry>, _) = match std::fs::read_to_string(&path) {
            Ok(text) => match serde_json::from_str(&text) {
                Ok(saved) => (saved, None),
                Err(e) => (Vec::new(), Some(format!("{}: {e}", path.display()))),
            },
            Err(_) => (Vec::new(), None),
        };
        let mut queue = lock(&self.queue);
        let recorded = std::mem::take(&mut queue.entries);
        for entry in saved {
            let shape = normalize(&entry.message);
            queue.push(entry, shape);
        }
        queue.path = Some(path);
        queue.changes += 1;
        queue.saved = if recorded.is_empty() && unreadable.is_none() { queue.changes } else { queue.saved };
        drop(queue);
        for Queued { entry, .. } in recorded {
            for _ in 0..entry.count {
                self.record(&entry.source, &entry.message, entry.at.clone());
            }
        }
        unreadable.map_or(Ok(()), Err)
    }

    /// Writes the queue to its file if it changed. The file is written outside the queue's lock: the logger never
    /// waits for the disk.
    pub fn save(&self) -> Result<(), String> {
        let _one = lock(&self.saving);
        let (path, entries, changes) = {
            let queue = lock(&self.queue);
            let Some(path) = queue.path.clone().filter(|_| queue.changes != queue.saved) else { return Ok(()) };
            (path, queue.entries.iter().map(|q| q.entry.clone()).collect::<Vec<_>>(), queue.changes)
        };
        write_json(&path, &serde_json::to_value(&entries).map_err(error_text)?)?;
        lock(&self.queue).saved = changes;
        Ok(())
    }

    pub fn entries(&self) -> Vec<ErrorEntry> {
        lock(&self.queue).entries.iter().map(|q| q.entry.clone()).collect()
    }

    /// The queued errors, each with the occurrences of it a report built from them now carries.
    pub fn snapshot(&self) -> Vec<(ErrorEntry, Carried)> {
        lock(&self.queue).entries.iter().map(|q| (q.entry.clone(), Carried { id: q.id, upto: q.recorded })).collect()
    }

    /// Takes out the occurrences a sent report carried, once: those recorded since stay, and a second report that
    /// carried the same ones takes out nothing more.
    pub fn clear(&self, carried: &[Carried]) {
        let mut queue = lock(&self.queue);
        for done in carried {
            if let Some(i) = queue.entries.iter().position(|q| q.id == done.id) {
                let queued = &mut queue.entries[i];
                queued.cleared = queued.cleared.max(done.upto);
                if queued.cleared >= queued.recorded {
                    queue.entries.remove(i);
                } else {
                    queued.entry.count = u32::try_from(queued.recorded - queued.cleared).unwrap_or(u32::MAX);
                }
            }
        }
        queue.changes += 1;
    }
}

/// The log plugin's target that queues every error-level entry (see `log_plugin`).
pub fn error_target() -> tauri_plugin_log::Target {
    use tauri_plugin_log::fern;
    let dispatch = fern::Dispatch::new().level(log::LevelFilter::Error).chain(fern::Output::call(|record| {
        ERRORS.record_log(record.target(), record.level(), &record.args().to_string());
    }));
    tauri_plugin_log::Target::new(tauri_plugin_log::TargetKind::Dispatch(dispatch))
}

// Scrubbing.

fn re(pattern: &str) -> Regex {
    Regex::new(pattern).expect("a valid pattern")
}

/// What the scrubber puts in place of what it takes out: kept as they are by every later pass.
static PLACEHOLDER: LazyLock<Regex> = LazyLock::new(|| re(r"<(?:redacted|ip|mac|email|host)>"));

/// Credentials, as StreamCore's Log.swift redacts them (its entries come scrubbed; the others don't).
static SECRETS: LazyLock<[(Regex, &str); 5]> = LazyLock::new(|| {
    [
        (re(r"(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+"), "${1} <redacted>"),
        (re(r#""(access_token|refresh_token|id_token|token|npsso)"\s*:\s*"[^"]*""#), r#""${1}":"<redacted>""#),
        (re(r#"\b(access_token|refresh_token|token|code)=[^&\s"']+"#), "${1}=<redacted>"),
        (re(r#"(oauth/token/)[^\s/?"']+"#), "${1}<redacted>"),
        (
            re(r#"(?i)\b(regist[_ ]?key|rp[_ ]?key|morning|account[_ ]?id|psn[_ ]?account[_ ]?id)(["']?\s*[:=]\s*["']?)[A-Za-z0-9+/=_-]{6,}"#),
            "${1}${2}<redacted>",
        ),
    ]
});
static HOME: LazyLock<Regex> = LazyLock::new(|| re(r#"/Users/[^/\s"'<>:]+"#));
static EMAIL: LazyLock<Regex> = LazyLock::new(|| re(r"(?i)[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}"));
static MAC: LazyLock<Regex> = LazyLock::new(|| re(r"(?i)\b[0-9a-f]{2}(?::[0-9a-f]{2}){5}\b|\b[0-9a-f]{2}(?:-[0-9a-f]{2}){5}\b"));
static IPV4: LazyLock<Regex> = LazyLock::new(|| re(r"\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b"));
static IPV6: LazyLock<Regex> = LazyLock::new(|| re(r"(?i)(?:[0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}(?:%[0-9a-z]+)?"));
/// A console's host ID, or a MAC address written without separators: 12 hex digits.
static HEX12: LazyLock<Regex> = LazyLock::new(|| re(r"(?i)\b[0-9a-f]{12}\b"));
static LOCAL_HOST: LazyLock<Regex> =
    LazyLock::new(|| re(r"(?i)\b[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9-]+)*\.local\b"));

/// Takes out of free text (log lines, messages, descriptions, crash notes) what could say who or where the user is:
/// the home folder, the user's and the Mac's names, addresses, e-mail, `.local` host names, credentials and every
/// string the UI knows is personal. Idempotent: scrubbing scrubbed text changes nothing.
pub struct Scrubber {
    /// The names to take out (none: nothing to take out).
    names: Option<Names>,
}

/// The longest name taken out: console names are short, and a longer one (a bogus reply) isn't worth a pattern.
pub const MAX_NAME: usize = 256;

/// The names to take out: one case-insensitive pattern, or, if that pattern can't be built (too big), each name
/// in turn, ignoring ASCII case.
enum Names {
    Pattern(Regex),
    Each(Vec<String>),
}

impl Names {
    fn new(names: Vec<String>, size_limit: usize) -> Self {
        let pattern = names.iter().map(|n| regex::escape(n)).collect::<Vec<_>>().join("|");
        match regex::RegexBuilder::new(&pattern).case_insensitive(true).size_limit(size_limit).build() {
            Ok(pattern) => Self::Pattern(pattern),
            Err(_) => Self::Each(names),
        }
    }

    fn replace_all(&self, text: &str, with: &str) -> String {
        match self {
            Self::Pattern(pattern) => pattern.replace_all(text, with).into_owned(),
            Self::Each(names) => names.iter().fold(text.to_string(), |text, name| replace_ascii_case(&text, name, with)),
        }
    }
}

/// `text` with every `name` in it, whatever its ASCII case, replaced by `with`.
fn replace_ascii_case(text: &str, name: &str, with: &str) -> String {
    let (bytes, needle) = (text.as_bytes(), name.as_bytes());
    let mut out = String::with_capacity(text.len());
    let (mut start, mut at) = (0, 0);
    while at + needle.len() <= bytes.len() {
        if text.is_char_boundary(at) && bytes[at..at + needle.len()].eq_ignore_ascii_case(needle) {
            out.push_str(&text[start..at]);
            out.push_str(with);
            at += needle.len();
            start = at;
        } else {
            at += 1;
        }
    }
    out.push_str(&text[start..]);
    out
}

impl Scrubber {
    /// `names`: the Mac's own (user, full name, host names) and the UI's `redact` list; under 3 characters ignored.
    /// Over `MAX_NAME` characters ignored.
    pub fn new<S: AsRef<str>>(names: impl IntoIterator<Item = S>) -> Self {
        Self::with_size_limit(names, 64 << 20)
    }

    /// `new`, with the name pattern's compiled size limit (past it, names are matched one by one).
    pub fn with_size_limit<S: AsRef<str>>(names: impl IntoIterator<Item = S>, size_limit: usize) -> Self {
        let mut names: Vec<String> = names
            .into_iter()
            .map(|n| n.as_ref().trim().to_string())
            .filter(|n| (3..=MAX_NAME).contains(&n.chars().count()))
            .collect();
        names.sort_by_key(|n| std::cmp::Reverse(n.len()));
        names.dedup();
        Self { names: (!names.is_empty()).then(|| Names::new(names, size_limit)) }
    }

    pub fn scrub(&self, text: &str) -> String {
        // A pass can leave new edges (a placeholder splits what was one word), so passes repeat until nothing
        // changes.
        let mut text = text.to_string();
        for _ in 0..4 {
            let next = self.pass(&text);
            if next == text {
                break;
            }
            text = next;
        }
        text
    }

    /// The home folder, credentials, e-mail and `.local` names first (a name inside one goes with it), then the
    /// names, then the addresses.
    fn pass(&self, text: &str) -> String {
        let mut text = outside_placeholders(text, |part| HOME.replace_all(part, "~").into_owned());
        for (pattern, with) in SECRETS.iter() {
            text = outside_placeholders(&text, |part| pattern.replace_all(part, *with).into_owned());
        }
        text = outside_placeholders(&text, |part| EMAIL.replace_all(part, "<email>").into_owned());
        text = outside_placeholders(&text, |part| LOCAL_HOST.replace_all(part, "<host>").into_owned());
        if let Some(names) = &self.names {
            text = outside_placeholders(&text, |part| names.replace_all(part, REDACTED));
        }
        text = outside_placeholders(&text, |part| MAC.replace_all(part, "<mac>").into_owned());
        text = outside_placeholders(&text, |part| {
            // Not a piece of a longer identifier (a UUID's last group is 12 hex digits too).
            HEX12
                .replace_all(part, |c: &Captures| {
                    let (before, after) = around(part, c);
                    keep_or(c, "<mac>", |_| before != Some('-') && after != Some('-'))
                })
                .into_owned()
        });
        text = outside_placeholders(&text, |part| {
            // Octets may be written with leading zeros (192.168.001.005).
            IPV4.replace_all(part, |c: &Captures| keep_or(c, "<ip>", |s| s.split('.').all(|octet| octet.parse::<u8>().is_ok())))
                .into_owned()
        });
        text = outside_placeholders(&text, |part| {
            IPV6.replace_all(part, |c: &Captures| {
                let found = c.get(0).map_or("", |m| m.as_str());
                // "addr:fe80::1": the match starts at the key's colon, which stays.
                let (lead, ip) = match found.strip_prefix(':') {
                    Some(rest) if !rest.starts_with(':') => (":", rest),
                    _ => ("", found),
                };
                let (before, after) = around(part, c);
                let before = if lead.is_empty() { before } else { None };
                let apart = !before.is_some_and(|c| c.is_alphanumeric() || matches!(c, ':' | '.' | '_'))
                    && !after.is_some_and(|c| c.is_alphanumeric() || matches!(c, ':' | '_'));
                if apart && ip.split('%').next().is_some_and(|ip| ip.parse::<std::net::Ipv6Addr>().is_ok()) {
                    format!("{lead}<ip>")
                } else {
                    found.to_string()
                }
            })
            .into_owned()
        });
        text
    }
}

/// The characters just before and just after a match in `text`.
fn around(text: &str, captures: &Captures) -> (Option<char>, Option<char>) {
    let found = captures.get(0).map_or(0..0, |m| m.range());
    (text[..found.start].chars().next_back(), text[found.end..].chars().next())
}

/// `with` in place of the match when `replace` says so; the match as it was otherwise.
fn keep_or(captures: &Captures, with: &str, replace: impl Fn(&str) -> bool) -> String {
    let found = captures.get(0).map_or("", |m| m.as_str());
    if replace(found) { with.to_string() } else { found.to_string() }
}

/// `f` applied to the text between placeholders, which stay as they are.
fn outside_placeholders(text: &str, f: impl Fn(&str) -> String) -> String {
    let mut out = String::with_capacity(text.len());
    let mut last = 0;
    for found in PLACEHOLDER.find_iter(text) {
        out.push_str(&f(&text[last..found.start()]));
        out.push_str(found.as_str());
        last = found.end();
    }
    out.push_str(&f(&text[last..]));
    out
}

/// `text` cut to at most `max` characters, as the Worker counts them (JavaScript's UTF-16 units).
fn cut(text: &str, max: usize) -> String {
    let mut used = 0;
    text.chars().take_while(|c| {
        used += c.len_utf16();
        used <= max
    })
    .collect()
}

/// The Worker's limits (its report schema): a field over one gets the whole report refused.
mod limits {
    pub const SIGNATURE: usize = 500;
    pub const EXCEPTION_TYPE: usize = 128;
    pub const SIGNAL: usize = 128;
    pub const CODES: usize = 256;
    pub const SUBTYPE: usize = 512;
    pub const TERMINATION: usize = 512;
    pub const ASI_LINES: usize = 50;
    pub const ASI_LINE: usize = 2000;
    pub const THREADS: usize = 1024;
    pub const FRAMES: usize = 2048;
    pub const SYMBOL: usize = 512;
    pub const THREAD_NAME: usize = 256;
    pub const IMAGES: usize = 2048;
    pub const IMAGE_NAME: usize = 256;
    pub const UUID: usize = 64;
    pub const ARCH: usize = 32;
    pub const TIME: usize = 64;
    pub const SOURCE: usize = 200;
    pub const LOG: usize = 256 * 1024;
    pub const VERSION: usize = 64;
    pub const OS: usize = 128;
    pub const MODEL: usize = 64;
}

/// `crash` within the Worker's limits; its free text (asi, termination, thread names) scrubbed.
fn crash_within_limits(crash: &Crash, scrubber: &Scrubber) -> Crash {
    use limits::*;
    let cut_opt = |text: &Option<String>, max: usize| text.as_ref().map(|t| cut(t, max));
    let signature = cut(&crash.signature, SIGNATURE);
    Crash {
        signature: if signature.trim().is_empty() { "unknown".into() } else { signature },
        at: cut(&crash.at, TIME),
        exception: Exception {
            kind: cut(&crash.exception.kind, EXCEPTION_TYPE),
            signal: cut(&crash.exception.signal, SIGNAL),
            codes: cut(&crash.exception.codes, CODES),
            subtype: cut_opt(&crash.exception.subtype, SUBTYPE),
        },
        termination: crash.termination.as_ref().map(|t| cut(&scrubber.scrub(t), TERMINATION)),
        asi: crash.asi.iter().take(ASI_LINES).map(|line| cut(&scrubber.scrub(line), ASI_LINE)).collect(),
        faulting_thread: crash.faulting_thread,
        threads: crash
            .threads
            .iter()
            .take(THREADS)
            .map(|thread| Thread {
                id: thread.id,
                crashed: thread.crashed,
                name: thread.name.as_ref().map(|n| cut(&scrubber.scrub(n), THREAD_NAME)),
                queue: thread.queue.as_ref().map(|q| cut(&scrubber.scrub(q), THREAD_NAME)),
                frames: thread
                    .frames
                    .iter()
                    .take(FRAMES)
                    .map(|frame| Frame { symbol: cut_opt(&frame.symbol, SYMBOL), ..frame.clone() })
                    .collect(),
            })
            .collect(),
        images: crash
            .images
            .iter()
            .take(IMAGES)
            .map(|image| Image {
                name: cut(&image.name, IMAGE_NAME),
                uuid: cut(&image.uuid, UUID),
                arch: cut(&image.arch, ARCH),
                ..image.clone()
            })
            .collect(),
    }
}

// Crashes.

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Exception {
    #[serde(rename = "type")]
    pub kind: String,
    pub signal: String,
    pub codes: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub subtype: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Frame {
    /// The index in `images` (absent for a frame in no known image).
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub image: Option<u64>,
    pub offset: u64,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub symbol: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Thread {
    /// The thread's index in the report.
    pub id: usize,
    pub crashed: bool,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub queue: Option<String>,
    pub frames: Vec<Frame>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Image {
    pub name: String,
    pub uuid: String,
    pub base: u64,
    pub size: u64,
    pub arch: String,
}

/// A crash, as reported: only these fields of the .ips (the rest can name the user, the Mac or its other apps).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Crash {
    pub signature: String,
    pub at: String,
    pub exception: Exception,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub termination: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub asi: Vec<String>,
    pub faulting_thread: usize,
    pub threads: Vec<Thread>,
    pub images: Vec<Image>,
}

/// The .ips header (its first line), if it's one of PlayFX's.
pub fn is_ours(header: &str) -> bool {
    serde_json::from_str::<Value>(header).is_ok_and(|h| h.get("bundleID").and_then(Value::as_str) == Some(BUNDLE_ID))
}

fn text(value: &Value, key: &str) -> Option<String> {
    value.get(key).and_then(Value::as_str).map(str::to_string)
}

fn number(value: &Value, key: &str) -> Option<u64> {
    value.get(key).and_then(Value::as_u64)
}

/// The crash in an .ips file's text (the header line, then the report): the whitelisted fields, unscrubbed (they
/// are scrubbed when a report is built, with the names the UI knows then).
pub fn parse_ips(contents: &str) -> Result<Crash, String> {
    let (header, body) = contents.split_once('\n').ok_or("not a crash report (one line)")?;
    let header: Value = serde_json::from_str(header).map_err(|e| format!("unreadable header: {e}"))?;
    let report: Value = serde_json::from_str(body).map_err(|e| format!("unreadable report: {e}"))?;
    let exception = report.get("exception").ok_or("no exception: not a crash")?;
    let all_threads = report.get("threads").and_then(Value::as_array).ok_or("no threads")?;
    let faulting = report.get("faultingThread").and_then(Value::as_u64).map_or(0, |n| n as usize);
    let threads: Vec<Thread> = all_threads
        .iter()
        .enumerate()
        .map(|(id, thread)| {
            let crashed = thread.get("triggered").and_then(Value::as_bool).unwrap_or(false) || id == faulting;
            let frames = thread.get("frames").and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
            let keep = if crashed || id == 0 { frames.len() } else { OTHER_THREAD_FRAMES };
            let frames = frames
                .iter()
                .take(keep)
                .map(|f| Frame { image: number(f, "imageIndex"), offset: number(f, "imageOffset").unwrap_or(0), symbol: text(f, "symbol") })
                .collect();
            Thread { id, crashed, name: text(thread, "name"), queue: text(thread, "queue"), frames }
        })
        .collect();
    let images: Vec<Image> = report
        .get("usedImages")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or_default()
        .iter()
        .map(|i| Image {
            name: text(i, "name").unwrap_or_default(),
            uuid: text(i, "uuid").unwrap_or_default(),
            base: number(i, "base").unwrap_or(0),
            size: number(i, "size").unwrap_or(0),
            arch: text(i, "arch").unwrap_or_default(),
        })
        .collect();
    let exception = Exception {
        kind: text(exception, "type").unwrap_or_default(),
        signal: text(exception, "signal").unwrap_or_default(),
        codes: text(exception, "codes").unwrap_or_default(),
        subtype: text(exception, "subtype"),
    };
    let termination = report.get("termination").and_then(|t| {
        let code = t.get("code").and_then(Value::as_i64);
        let parts: Vec<String> = [
            text(t, "namespace").zip(code).map(|(namespace, code)| format!("Namespace {namespace}, Code {code}")),
            text(t, "indicator"),
        ]
        .into_iter()
        .flatten()
        .collect();
        (!parts.is_empty()).then(|| parts.join(", "))
    });
    let asi = match report.get("asi") {
        Some(Value::Object(by_image)) => by_image
            .values()
            .flat_map(|lines| lines.as_array().map(Vec::as_slice).unwrap_or_default())
            .filter_map(|line| line.as_str().map(str::to_string))
            .collect(),
        _ => Vec::new(),
    };
    let at = [text(&header, "timestamp"), text(&report, "captureTime")]
        .into_iter()
        .flatten()
        .find_map(|t| ips_time(&t))
        .unwrap_or_else(now_iso);
    let faulting_thread = faulting.min(threads.len().saturating_sub(1));
    let signature = signature(&exception, threads.get(faulting_thread), &images);
    Ok(Crash { signature, at, exception, termination, asi, faulting_thread, threads, images })
}

/// "EXC_BAD_ACCESS SIGSEGV · psrp-desktop+0x1a2b3c · …": the exception and the crashed thread's first three
/// frames (the symbol when the .ips has one).
pub fn signature(exception: &Exception, crashed: Option<&Thread>, images: &[Image]) -> String {
    let head = [exception.kind.as_str(), exception.signal.as_str()].into_iter().filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" ");
    let frames = crashed.map(|t| t.frames.as_slice()).unwrap_or_default().iter().take(3).map(|frame| match &frame.symbol {
        Some(symbol) => symbol.clone(),
        None => {
            let image = frame.image.and_then(|i| images.get(i as usize)).map_or("???", |i| i.name.as_str());
            format!("{image}+0x{:x}", frame.offset)
        }
    });
    std::iter::once(head).chain(frames).filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" · ")
}

/// A Mach exception type's name ("EXC_BAD_ACCESS"), as MetricKit gives its number.
pub fn exception_name(number: i64) -> String {
    match number {
        1 => "EXC_BAD_ACCESS".into(),
        2 => "EXC_BAD_INSTRUCTION".into(),
        3 => "EXC_ARITHMETIC".into(),
        4 => "EXC_EMULATION".into(),
        5 => "EXC_SOFTWARE".into(),
        6 => "EXC_BREAKPOINT".into(),
        10 => "EXC_CRASH".into(),
        11 => "EXC_RESOURCE".into(),
        12 => "EXC_GUARD".into(),
        _ => format!("EXC_{number}"),
    }
}

/// A signal's name ("SIGSEGV"), as MetricKit gives its number.
pub fn signal_name(number: i64) -> String {
    match number {
        4 => "SIGILL".into(),
        5 => "SIGTRAP".into(),
        6 => "SIGABRT".into(),
        8 => "SIGFPE".into(),
        9 => "SIGKILL".into(),
        10 => "SIGBUS".into(),
        11 => "SIGSEGV".into(),
        12 => "SIGSYS".into(),
        _ => format!("SIG{number}"),
    }
}

/// A MetricKit frame's image base and offset in it, from its `address` and `offsetIntoBinaryTextSegment`. Apple
/// documents the latter as the offset, but some macOS and iOS versions put the image's load address there instead;
/// of the two numbers, the offset is the smaller (an image is loaded far above its own size), so either way comes out
/// right. With no address, or one below the value, the value is taken as the offset.
pub fn frame_base_and_offset(address: u64, value: u64) -> (u64, u64) {
    let other = address.saturating_sub(value);
    if value <= address && value > other { (value, other) } else { (other, value) }
}

/// The crash in a MetricKit inbox file (see StreamCore's CrashDiagnostics): `{"format": 1, "timeStampBegin",
/// "timeStampEnd", "diagnostic": <MXCrashDiagnostic's JSON>}`, as the same whitelisted fields as an .ips gives.
/// MetricKit has no symbols, thread names or image sizes: frames name their image and offset, and are symbolicated
/// with the build's dSYM.
pub fn parse_metrickit(contents: &str) -> Result<Crash, String> {
    let file: Value = serde_json::from_str(contents).map_err(|e| format!("unreadable crash diagnostic: {e}"))?;
    if file.get("format").and_then(Value::as_u64) != Some(1) {
        return Err("not a crash diagnostic in a format this version reads".into());
    }
    let diagnostic = file.get("diagnostic").filter(|d| d.is_object()).ok_or("no diagnostic")?;
    let meta = diagnostic.get("diagnosticMetaData").cloned().unwrap_or(Value::Null);
    let stacks = diagnostic
        .get("callStackTree")
        .and_then(|tree| tree.get("callStacks"))
        .and_then(Value::as_array)
        .ok_or("no call stacks")?;
    let arch = text(&meta, "platformArchitecture").unwrap_or_else(|| "arm64".into());
    let mut images: Vec<Image> = Vec::new();
    let mut threads: Vec<Thread> = Vec::new();
    for (id, stack) in stacks.iter().enumerate() {
        let crashed = stack.get("threadAttributed").and_then(Value::as_bool).unwrap_or(false);
        let keep = if crashed || id == 0 { usize::MAX } else { OTHER_THREAD_FRAMES };
        let mut frames = Vec::new();
        // The root frame is the innermost; each one's first sub-frame is its caller.
        let mut next = stack.get("callStackRootFrames").and_then(Value::as_array).and_then(|roots| roots.first());
        while let Some(frame) = next.filter(|_| frames.len() < keep) {
            let (base, offset) = frame_base_and_offset(number(frame, "address").unwrap_or(0), number(frame, "offsetIntoBinaryTextSegment").unwrap_or(0));
            let image = text(frame, "binaryUUID").map(|uuid| {
                let uuid = uuid.to_lowercase();
                let at = images.iter().position(|i| i.uuid == uuid).unwrap_or_else(|| {
                    let name = text(frame, "binaryName").unwrap_or_default();
                    // MetricKit gives the Mac's architecture (arm64e); the app's own binary is built for this
                    // build's (arm64), and its dSYM is symbolicated with that.
                    let arch = if name == env!("CARGO_PKG_NAME") { arch_name(std::env::consts::ARCH).to_string() } else { arch.clone() };
                    images.push(Image { name, uuid, base, size: 0, arch });
                    images.len() - 1
                });
                at as u64
            });
            frames.push(Frame { image, offset, symbol: None });
            next = frame.get("subFrames").and_then(Value::as_array).and_then(|subs| subs.first());
        }
        threads.push(Thread { id, crashed, name: None, queue: None, frames });
    }
    let named = |key: &str, name: fn(i64) -> String| meta.get(key).and_then(Value::as_i64).map(name).unwrap_or_default();
    let exception = Exception {
        kind: named("exceptionType", exception_name),
        signal: named("signal", signal_name),
        codes: meta
            .get("exceptionCode")
            .and_then(|code| code.as_u64().or_else(|| code.as_i64().map(|n| n as u64)))
            .map(|code| format!("0x{code:016x}"))
            .unwrap_or_default(),
        subtype: None,
    };
    let asi = meta.get("objectiveCexceptionReason").and_then(|reason| text(reason, "composedMessage")).into_iter().collect();
    let faulting_thread = threads.iter().position(|t| t.crashed).unwrap_or(0);
    let signature = signature(&exception, threads.get(faulting_thread), &images);
    Ok(Crash {
        signature,
        at: text(&file, "timeStampEnd").unwrap_or_else(now_iso),
        exception,
        termination: text(&meta, "terminationReason"),
        asi,
        faulting_thread,
        threads,
        images,
    })
}

// The report.

/// The app, as a report names it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct AppInfo {
    pub version: String,
    pub commit: String,
    pub os: String,
    pub model: String,
    pub arch: String,
}

/// "arm64" or "x86_64", as Apple names them.
pub fn arch_name(arch: &str) -> &str {
    if arch == "aarch64" { "arm64" } else { arch }
}

/// The Mac's model identifier ("Mac14,2"), or "" if it can't be read.
pub fn hw_model() -> String {
    crate::sysctl_text(c"hw.model")
}

/// The names this Mac would give away: the user's account and full name (the passwd entry), its host name (with
/// and without ".local") and its computer name ("Jane's MacBook Pro").
pub fn mac_names() -> Vec<String> {
    let mut names = Vec::new();
    unsafe {
        let entry = libc::getpwuid(libc::getuid());
        if !entry.is_null() {
            for field in [(*entry).pw_name, (*entry).pw_gecos] {
                if !field.is_null() {
                    names.push(std::ffi::CStr::from_ptr(field).to_string_lossy().into_owned());
                }
            }
        }
        let mut host = [0u8; 256];
        if libc::gethostname(host.as_mut_ptr().cast(), host.len()) == 0 {
            let host = String::from_utf8_lossy(host.split(|&b| b == 0).next().unwrap_or_default()).into_owned();
            names.push(host.trim_end_matches(".local").to_string());
            names.push(host);
        }
    }
    if let Some(name) = computer_name() {
        names.push(name);
    }
    names
}

unsafe extern "C" {
    fn SCDynamicStoreCopyComputerName(store: *const std::ffi::c_void, encoding: *mut u32) -> *const std::ffi::c_void;
    fn CFStringGetCString(string: *const std::ffi::c_void, buffer: *mut std::ffi::c_char, size: isize, encoding: u32) -> u8;
    fn CFRelease(object: *const std::ffi::c_void);
}

/// The Mac's computer name ("Jane's MacBook Pro"), as System Settings › Sharing shows it.
fn computer_name() -> Option<String> {
    const UTF8: u32 = 0x0800_0100; // kCFStringEncodingUTF8
    unsafe {
        let name = SCDynamicStoreCopyComputerName(std::ptr::null(), std::ptr::null_mut());
        if name.is_null() {
            return None;
        }
        let mut buffer = [0 as std::ffi::c_char; 1024];
        let copied = CFStringGetCString(name, buffer.as_mut_ptr(), buffer.len() as isize, UTF8) != 0;
        CFRelease(name);
        copied.then(|| std::ffi::CStr::from_ptr(buffer.as_ptr()).to_string_lossy().trim().to_string())
    }
}

/// What a report is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Crash,
    Error,
    Manual,
}

impl Kind {
    fn name(self) -> &'static str {
        match self {
            Kind::Crash => "crash",
            Kind::Error => "error",
            Kind::Manual => "manual",
        }
    }
}

#[derive(Serialize)]
struct Payload<'a> {
    schema: u32,
    kind: &'static str,
    app: &'a AppInfo,
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    crash: Option<Crash>,
    errors: Vec<ErrorEntry>,
    log: String,
}

/// A report, ready to send: the body, and the queued errors it carries (cleared once it's sent).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Built {
    pub body: String,
    pub errors: Vec<ErrorEntry>,
}

/// What goes into a report, unscrubbed.
pub struct Contents<'a> {
    pub kind: Kind,
    pub description: Option<&'a str>,
    pub crash: Option<&'a Crash>,
    pub errors: &'a [ErrorEntry],
    pub log: &'a str,
}

/// The report's body (pretty JSON, as it's shown and sent): every free text scrubbed and cut, and the whole kept
/// under [`MAX_BODY`] by dropping the oldest log lines first, then the threads other than the crashed one and
/// thread 0, then the oldest errors.
pub fn build(app: &AppInfo, contents: &Contents, scrubber: &Scrubber) -> Built {
    let app = AppInfo {
        version: cut(&app.version, limits::VERSION),
        commit: cut(&app.commit, limits::VERSION),
        os: cut(&app.os, limits::OS),
        model: cut(&app.model, limits::MODEL),
        arch: cut(&app.arch, limits::ARCH),
    };
    let crash = contents.crash.map(|crash| crash_within_limits(crash, scrubber));
    let mut sent: Vec<ErrorEntry> = contents.errors.to_vec();
    sent.sort_by(|a, b| a.at.cmp(&b.at));
    sent.drain(..sent.len().saturating_sub(MAX_ERRORS));
    let lines = if contents.kind == Kind::Error { ERROR_LOG_LINES } else { LOG_LINES };
    let mut log: Vec<String> = crate::native::tail_lines(contents.log, lines).lines().map(|l| scrubber.scrub(l)).collect();
    // The log within the Worker's limit: the oldest lines go first (the newest is cut if it's over on its own).
    let units = |line: &String| line.encode_utf16().count() + 1;
    let mut over = log.iter().map(units).sum::<usize>().saturating_sub(limits::LOG + 1);
    while over > 0 && log.len() > 1 {
        over = over.saturating_sub(units(&log.remove(0)));
    }
    if let Some(last) = log.last_mut().filter(|_| over > 0) {
        *last = cut(last, limits::LOG);
    }
    let mut payload = Payload {
        schema: 1,
        kind: contents.kind.name(),
        app: &app,
        description: contents.description.filter(|_| contents.kind == Kind::Manual).map(|d| cut(&scrubber.scrub(d), MAX_DESCRIPTION)),
        crash,
        errors: sent
            .iter()
            .map(|e| ErrorEntry {
                at: cut(&e.at, limits::TIME),
                message: cut(&scrubber.scrub(&e.message), MAX_MESSAGE),
                source: cut(&scrubber.scrub(&e.source), limits::SOURCE),
                count: e.count,
            })
            .collect(),
        log: log.join("\n"),
    };
    loop {
        let body = serde_json::to_string_pretty(&payload).unwrap_or_default();
        if body.len() <= MAX_BODY {
            return Built { body, errors: sent };
        }
        let over = body.len() - MAX_BODY;
        if !log.is_empty() {
            // The oldest lines, about as many bytes as it's over.
            let (mut count, mut dropped) = (0, 0);
            while count < log.len() && dropped < over {
                dropped += log[count].len() + 1;
                count += 1;
            }
            log.drain(..count);
            payload.log = log.join("\n");
        } else if let Some(i) =
            payload.crash.as_ref().and_then(|c| c.threads.iter().rposition(|t| !t.crashed && t.id != 0))
            && let Some(crash) = payload.crash.as_mut()
        {
            crash.threads.remove(i);
        } else if !payload.errors.is_empty() {
            payload.errors.remove(0);
            sent.remove(0);
        } else {
            return Built { body, errors: sent };
        }
    }
}

// Sending.

/// Why a report wasn't sent, and whether sending it again could go better.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SendError {
    pub message: String,
    /// The server refused this report for good (a 4xx other than 408 and 429): sent again, it's refused again.
    pub refused: bool,
}

impl SendError {
    /// A failure worth trying again (no network, a timeout, the server busy or down).
    pub fn again(message: impl Into<String>) -> Self {
        Self { message: message.into(), refused: false }
    }

    pub fn refused(message: impl Into<String>) -> Self {
        Self { message: message.into(), refused: true }
    }
}

impl From<String> for SendError {
    fn from(message: String) -> Self {
        Self::again(message)
    }
}

/// Posts a report, as the app does it (reqwest in the app, a fake in tests): the server's id for it, or why not.
pub trait Sender: Send + Sync {
    fn send(&self, url: &Url, body: &str) -> Result<String, SendError>;
}

/// The server's id for the report from its reply, or what the reply says went wrong.
pub fn reply_id(status: u16, body: &str) -> Result<String, SendError> {
    let reply: Value = serde_json::from_str(body).unwrap_or(Value::Null);
    match status {
        200..=299 => text(&reply, "id").ok_or_else(|| SendError::again("the server's reply has no report id")),
        413 => Err(SendError::refused("the report is too large")),
        429 => Err(SendError::again("too many reports from this network; try again later")),
        408 => Err(SendError::again("the server timed out waiting for it (408)")),
        400..=499 => Err(SendError::refused(match text(&reply, "error") {
            Some(error) => format!("the server refused it ({status}: {})", cut(&error, 200)),
            None => format!("the server refused it ({status})"),
        })),
        _ => Err(SendError::again(format!("the server had a problem ({status})"))),
    }
}

/// Reports over HTTPS (reqwest, with rustls like the updater).
pub struct HttpSender {
    pub timeout: Duration,
}

impl Sender for HttpSender {
    fn send(&self, url: &Url, body: &str) -> Result<String, SendError> {
        if rustls::crypto::CryptoProvider::get_default().is_none() {
            let _ = rustls::crypto::ring::default_provider().install_default();
        }
        let client = reqwest::Client::builder().timeout(self.timeout).build().map_err(error_text)?;
        let request = client.post(url.as_str()).header("content-type", "application/json").body(body.to_string());
        let timeout = self.timeout.as_secs();
        tauri::async_runtime::block_on(async move {
            let response = request.send().await.map_err(|e| {
                SendError::again(if e.is_timeout() {
                    format!("no answer from the server in {timeout} s")
                } else if e.is_connect() {
                    "couldn't reach the server".to_string()
                } else {
                    e.to_string()
                })
            })?;
            let status = response.status().as_u16();
            let text = response.text().await.unwrap_or_default();
            reply_id(status, &text)
        })
    }
}

/// The endpoint: [`REPORTS_URL`], or the one `PLAYFX_REPORTS_ENDPOINT` names (https anywhere, http only on this
/// Mac).
pub fn endpoint(value: Option<&str>) -> Result<Url, String> {
    let Some(text) = value.map(str::trim).filter(|text| !text.is_empty()) else {
        return REPORTS_URL.parse().map_err(error_text);
    };
    let url: Url = text.parse().map_err(|e| format!("{ENDPOINT_ENV} isn't a URL: {e}"))?;
    match url.scheme() {
        "https" => Ok(url),
        "http" if crate::is_loopback(&url) => Ok(url),
        _ => Err(format!("{ENDPOINT_ENV} must be an https URL, or http on this Mac (127.0.0.1)")),
    }
}

// The reports service: crashes found, the settings, building and sending.

/// What the UI sends at launch and on every change: the automatic mode, and the strings it knows are personal.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct ReportSettings {
    pub auto: bool,
    pub redact: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RequestKind {
    Crash,
    Manual,
}

/// A report the UI asks to preview or send.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReportRequest {
    pub kind: RequestKind,
    #[serde(default)]
    pub crash_id: Option<String>,
    #[serde(default)]
    pub description: Option<String>,
}

/// A crash found and not yet sent or dismissed: `pending/<id>.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingCrash {
    pub crash: Crash,
    /// The app's log up to the crash (the session that crashed, unscrubbed).
    pub log: String,
}

/// `state.json`: the crash reports already seen (pending, sent or dismissed), and how many times each one that
/// couldn't be read yet was tried.
#[derive(Debug, Default, Serialize, Deserialize)]
struct State {
    seen: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    tries: BTreeMap<String, u32>,
}

/// Where crashes come from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CrashSource {
    /// The .ips files macOS writes (the GitHub edition): PlayFX's are told from other apps' by their header.
    Ips,
    /// The inbox StreamCore fills from MetricKit (the App Store edition): one JSON file per crash, delivered at the
    /// launch after it, deleted once it's pending.
    MetricKit,
}

/// Where the reports module keeps and finds things.
#[derive(Debug, Clone)]
pub struct Paths {
    /// `<app_data_dir>/reports`: errors.json, state.json, pending/.
    pub dir: PathBuf,
    /// The app's log, playfx.log (the log plugin rotates it out to `playfx_<date>.log` beside it).
    pub log: PathBuf,
    /// ~/Library/Logs/DiagnosticReports (.ips), or `<app_data_dir>/reports/metrickit` (MetricKit).
    pub crashes: PathBuf,
    pub source: CrashSource,
}

#[derive(Default)]
struct Schedule {
    /// The automatic mode's next try: pending crashes (after a failure), queued errors.
    crashes: Option<Instant>,
    errors: Option<Instant>,
}

/// A report shown: what it was asked for, what it is, and the queued errors it carries.
struct Preview {
    request: ReportRequest,
    built: Built,
    carried: Vec<Carried>,
}

/// The queued occurrences `built` carries, from the snapshot of the queue its errors came from.
fn carried(built: &Built, queued: &[(ErrorEntry, Carried)]) -> Vec<Carried> {
    queued
        .iter()
        .filter(|(entry, _)| built.errors.iter().any(|e| e.source == entry.source && e.message == entry.message))
        .map(|(_, carried)| *carried)
        .collect()
}

/// A log line's local time, "2026-12-18 11:22:33", from the log plugin's "[2026-12-18][11:22:33]…".
fn line_time(line: &str) -> Option<String> {
    let bytes = line.as_bytes();
    let framed = bytes.len() > 21 && bytes[0] == b'[' && &bytes[11..13] == b"][" && bytes[21] == b']';
    framed.then(|| format!("{} {}", &line[1..11], &line[13..21]))
}

/// An .ips time ("2026-12-18 11:22:33.50 +0100") as the log plugin writes local times, "2026-12-18 11:22:33".
fn ips_local(stamp: &str) -> Option<String> {
    ips_time(stamp)?;
    let (date, time) = stamp.split_once(' ')?;
    Some(format!("{date} {}", time.get(..8)?))
}

/// When the session an .ips is about ran, in the log's local times.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CrashTimes {
    /// When it was launched (the report's `procLaunch`).
    pub launched: Option<String>,
    /// When it crashed (the report's `captureTime`); without one, when macOS wrote the report (the header's
    /// `timestamp`, up to seconds later: the app may be running again by then).
    pub crashed: String,
}

pub fn ips_times(contents: &str) -> Option<CrashTimes> {
    let (header, body) = contents.split_once('\n').unwrap_or((contents, ""));
    let (header, body) = (serde_json::from_str::<Value>(header).ok(), serde_json::from_str::<Value>(body).ok());
    let local = |value: &Option<Value>, key: &str| value.as_ref().and_then(|v| text(v, key)).and_then(|t| ips_local(&t));
    let crashed = local(&body, "captureTime").or_else(|| local(&header, "timestamp"))?;
    Some(CrashTimes { launched: local(&body, "procLaunch"), crashed })
}

/// Whether a log line is a launch's first ("PlayFX 0.2.4 (e2b1f44) on macOS 27.2 starting", see
/// `attach_streamcore`).
fn is_launch_line(line: &str) -> bool {
    line.contains("][desktop_lib] PlayFX ") && line.ends_with(" starting")
}

pub struct Reports {
    pub paths: Paths,
    pub errors: &'static ErrorQueue,
    pub sender: &'static dyn Sender,
    pub endpoint: Result<Url, String>,
    pub app: AppInfo,
    /// The Mac's own names (see [`mac_names`]).
    pub names: Vec<String>,
    settings: Mutex<ReportSettings>,
    /// Every console name and ID the UI or the native side named (`names.json`, never shrinking but for the
    /// oldest past [`KNOWN_KEPT`]): a console forgotten or never paired stays out of the logs reports carry.
    known: Mutex<Vec<String>>,
    /// The reports shown (previewed), newest last: what "Send" sends, byte for byte.
    previews: Mutex<Vec<Preview>>,
    schedule: Mutex<Schedule>,
    /// When to look for crash reports again (see [`RESCANS`]).
    rescans: Mutex<Vec<Instant>>,
    /// One send at a time, so a crash is never sent twice (by hand and in the background).
    sending: Mutex<()>,
}

/// A file's first line (an .ips header), without reading the rest.
fn first_line(path: &Path) -> Option<String> {
    use std::io::BufRead;
    let mut line = String::new();
    std::io::BufReader::new(std::fs::File::open(path).ok()?).read_line(&mut line).ok()?;
    Some(line)
}

fn write_json(path: &Path, value: &Value) -> Result<(), String> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(error_text)?;
    }
    let partial = path.with_extension("json.partial");
    std::fs::write(&partial, serde_json::to_string_pretty(value).map_err(error_text)?).map_err(error_text)?;
    std::fs::rename(&partial, path).map_err(error_text)
}

/// A crash id as the UI may pass it: an .ips file's name, nothing that reaches outside pending/.
fn is_crash_id(id: &str) -> bool {
    !id.is_empty() && !id.starts_with('.') && id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
}

impl Reports {
    pub fn new(paths: Paths, errors: &'static ErrorQueue, sender: &'static dyn Sender, endpoint: Result<Url, String>, app: AppInfo, names: Vec<String>) -> Self {
        Self {
            paths,
            errors,
            sender,
            endpoint,
            app,
            names,
            settings: Mutex::new(ReportSettings::default()),
            known: Mutex::new(Vec::new()),
            previews: Mutex::new(Vec::new()),
            schedule: Mutex::new(Schedule::default()),
            rescans: Mutex::new(Vec::new()),
            sending: Mutex::new(()),
        }
    }

    fn pending_path(&self, id: &str) -> PathBuf {
        self.paths.dir.join("pending").join(format!("{id}.json"))
    }

    fn log_tail(&self, lines: usize) -> String {
        crate::native::tail_lines(&std::fs::read_to_string(&self.paths.log).unwrap_or_default(), lines)
    }

    /// The log's last `lines` lines written by the time `times` crashed, from playfx.log and the files rotated out
    /// of it: the session that crashed then, whatever ran since. The log as it is now when no line is that old.
    fn log_at(&self, times: Option<&CrashTimes>, lines: usize) -> String {
        let Some(times) = times else { return self.log_tail(lines) };
        let local = times.crashed.as_str();
        let texts = self.log_texts();
        let all: Vec<&str> = texts.iter().flat_map(|text| text.lines()).collect();
        // The last line written by the crash's time; the lines with no time after it are part of it.
        let Some(last) = all.iter().rposition(|line| line_time(line).is_some_and(|t| t.as_str() <= local)) else {
            return self.log_tail(lines);
        };
        let mut end = all[last + 1..].iter().position(|line| line_time(line).is_some()).map_or(all.len(), |n| last + 1 + n);
        // The log has seconds, the crash a fraction of one: a launch in the crash's second, after the crashed
        // session's own, is the next session's, and it and what follows are left out. The session's own launch
        // line is the first at or after its launch (written during setup, maybe a second after it); with no
        // launch time, the first in the crash's second may be its own, so only one after that is cut.
        let in_crash_second = |line: &&str| is_launch_line(line) && line_time(line).is_some_and(|t| t == local);
        let own = all[..end].iter().position(|line| match times.launched.as_deref() {
            Some(launched) => is_launch_line(line) && line_time(line).is_some_and(|t| t.as_str() >= launched),
            None => in_crash_second(line),
        });
        if let Some(next) = own.and_then(|own| all[own + 1..end].iter().position(in_crash_second).map(|n| own + 1 + n)) {
            end = next;
        }
        all[end.saturating_sub(lines)..end].join("\n")
    }

    /// The log's files, oldest first: those rotated out of playfx.log, then playfx.log.
    fn log_texts(&self) -> Vec<String> {
        let stem = self.paths.log.file_stem().and_then(|s| s.to_str()).unwrap_or_default();
        let rotated = format!("{stem}_");
        let dir = self.paths.log.parent().map(Path::to_path_buf).unwrap_or_default();
        let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
            .map(|dir| dir.flatten().map(|e| e.path()).collect::<Vec<_>>())
            .unwrap_or_default()
            .into_iter()
            .filter(|path| path.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with(&rotated) && n.ends_with(".log")))
            .collect();
        // Rotated files are named by the time they were rotated out: oldest first, then the one written now.
        files.sort();
        files.push(self.paths.log.clone());
        files.iter().filter_map(|f| std::fs::read_to_string(f).ok()).collect()
    }

    /// The log's last `lines` lines before its last launch line. MetricKit delivers a crash at the launch after it,
    /// so the session that crashed is the one before the launch that received it: this one (its launch line is
    /// written once StreamCore is attached, which starts the delivery), or, for a crash received too late in a run
    /// to be scanned then, the one before this launch, whose line isn't written yet when reports start.
    fn log_before_launch(&self, lines: usize) -> String {
        let texts = self.log_texts();
        let all: Vec<&str> = texts.iter().flat_map(|text| text.lines()).collect();
        let end = all.iter().rposition(|line| is_launch_line(line)).unwrap_or(all.len());
        all[end.saturating_sub(lines)..end].join("\n")
    }

    /// Looks for new crashes: in macOS's .ips files or in MetricKit's inbox, as `paths.source` says. Returns the new
    /// ones' ids.
    pub fn scan(&self) -> Result<Vec<String>, String> {
        match self.paths.source {
            CrashSource::Ips => self.scan_ips(),
            CrashSource::MetricKit => self.scan_inbox(),
        }
    }

    /// Takes the crashes StreamCore wrote into the inbox (`<id>.json`; `.partial` ones are still being written):
    /// each one is kept in pending/ with the log of the session before the launch that received it, then deleted
    /// from the inbox. One that can't be read is tried again at the next look, [`READ_TRIES`] times, then deleted.
    fn scan_inbox(&self) -> Result<Vec<String>, String> {
        let state_path = self.paths.dir.join("state.json");
        let mut state: State = std::fs::read_to_string(&state_path).ok().and_then(|text| serde_json::from_str(&text).ok()).unwrap_or_default();
        let mut present = BTreeSet::new();
        let mut found = Vec::new();
        let remove = |path: &Path, id: &str| {
            std::fs::remove_file(path).unwrap_or_else(|error| log::warn!("Couldn't remove the crash diagnostic {id}: {error}"));
        };
        for entry in std::fs::read_dir(&self.paths.crashes).map(|dir| dir.flatten().collect::<Vec<_>>()).unwrap_or_default() {
            let path = entry.path();
            let Some(id) = path.file_stem().and_then(|s| s.to_str()).filter(|_| path.extension().is_some_and(|e| e == "json")) else {
                continue;
            };
            if !is_crash_id(id) {
                continue;
            }
            present.insert(id.to_string());
            // Already taken (its file couldn't be removed then): not twice.
            if state.seen.contains(id) {
                remove(&path, id);
                continue;
            }
            match std::fs::read_to_string(&path).map_err(error_text).and_then(|contents| parse_metrickit(&contents)) {
                Ok(crash) => {
                    let pending = PendingCrash { crash, log: self.log_before_launch(LOG_LINES) };
                    write_json(&self.pending_path(id), &serde_json::to_value(&pending).map_err(error_text)?)?;
                    log::info!("Found a crash report ({id}): it's waiting to be sent");
                    state.seen.insert(id.to_string());
                    state.tries.remove(id);
                    remove(&path, id);
                    found.push(id.to_string());
                }
                Err(error) => {
                    let tries = state.tries.entry(id.to_string()).or_default();
                    *tries += 1;
                    if *tries >= READ_TRIES {
                        log::warn!("Skipped a crash diagnostic ({id}): {error}");
                        state.tries.remove(id);
                        remove(&path, id);
                    } else {
                        log::warn!("Couldn't read a crash diagnostic yet ({id}, it's tried again): {error}");
                    }
                }
            }
        }
        state.seen.retain(|id| present.contains(id));
        state.tries.retain(|id, _| present.contains(id));
        write_json(&state_path, &serde_json::to_value(&state).map_err(error_text)?)?;
        Ok(found)
    }

    /// Looks for PlayFX crash reports macOS wrote since the last look; each new one is kept in pending/ with the
    /// log up to its time. The very first time, every report already there counts as seen. One that can't be read
    /// (macOS may still be writing it) is tried again at the next look, [`READ_TRIES`] times. Returns the new ones'
    /// ids.
    fn scan_ips(&self) -> Result<Vec<String>, String> {
        let state_path = self.paths.dir.join("state.json");
        let first_run = !state_path.exists();
        let mut state: State = match std::fs::read_to_string(&state_path) {
            Ok(text) => serde_json::from_str(&text).unwrap_or_default(),
            Err(_) => State::default(),
        };
        let mut ours = BTreeSet::new();
        let mut found = Vec::new();
        for entry in std::fs::read_dir(&self.paths.crashes).map(|dir| dir.flatten().collect::<Vec<_>>()).unwrap_or_default() {
            let path = entry.path();
            let Some(id) = path.file_stem().and_then(|s| s.to_str()).filter(|_| path.extension().is_some_and(|e| e == "ips")) else {
                continue;
            };
            // Only the header line, to tell PlayFX's reports from other apps' (some are megabytes).
            if !is_crash_id(id) || !first_line(&path).is_some_and(|header| is_ours(&header)) {
                continue;
            }
            ours.insert(id.to_string());
            if state.seen.contains(id) || first_run {
                state.seen.insert(id.to_string());
                continue;
            }
            let contents = std::fs::read_to_string(&path).map_err(error_text);
            match contents.and_then(|contents| parse_ips(&contents).map(|crash| (crash, ips_times(&contents)))) {
                Ok((crash, times)) => {
                    let pending = PendingCrash { crash, log: self.log_at(times.as_ref(), LOG_LINES) };
                    write_json(&self.pending_path(id), &serde_json::to_value(&pending).map_err(error_text)?)?;
                    log::info!("Found a crash report ({id}): it's waiting to be sent");
                    state.seen.insert(id.to_string());
                    state.tries.remove(id);
                    found.push(id.to_string());
                }
                Err(error) => {
                    let tries = state.tries.entry(id.to_string()).or_default();
                    *tries += 1;
                    if *tries >= READ_TRIES {
                        log::warn!("Skipped a crash report ({id}): {error}");
                        state.tries.remove(id);
                        state.seen.insert(id.to_string());
                    } else {
                        log::warn!("Couldn't read a crash report yet ({id}, it's tried again): {error}");
                    }
                }
            }
        }
        // macOS deletes old reports: forget them too.
        state.seen.retain(|id| ours.contains(id));
        state.tries.retain(|id, _| ours.contains(id));
        write_json(&state_path, &serde_json::to_value(&state).map_err(error_text)?)?;
        Ok(found)
    }

    /// The crashes waiting, oldest first.
    pub fn pending_crashes(&self) -> Vec<(String, PendingCrash)> {
        let dir = self.paths.dir.join("pending");
        let mut crashes: Vec<(String, PendingCrash)> = std::fs::read_dir(dir)
            .map(|dir| dir.flatten().collect::<Vec<_>>())
            .unwrap_or_default()
            .into_iter()
            .filter_map(|entry| {
                let path = entry.path();
                // Not a write cut short (`<id>.json.partial`).
                path.extension().filter(|e| *e == "json")?;
                let id = path.file_stem()?.to_str()?.to_string();
                let pending = serde_json::from_str(&std::fs::read_to_string(&path).ok()?).ok()?;
                Some((id, pending))
            })
            .collect();
        crashes.sort_by(|a, b| a.1.crash.at.cmp(&b.1.crash.at).then(a.0.cmp(&b.0)));
        crashes
    }

    /// `{"crashes": [{"id", "at", "signature"}], "errors": <queued>}`.
    pub fn pending(&self) -> Value {
        let crashes: Vec<Value> = self
            .pending_crashes()
            .into_iter()
            .map(|(id, p)| json!({"id": id, "at": p.crash.at, "signature": p.crash.signature}))
            .collect();
        json!({"crashes": crashes, "errors": self.errors.entries().len()})
    }

    pub fn configure(&self, settings: ReportSettings) {
        let turned_on = settings.auto && !lock(&self.settings).auto;
        self.remember(&settings.redact);
        *lock(&self.settings) = settings;
        if turned_on {
            // Turned on: what's waiting goes now.
            *lock(&self.schedule) = Schedule::default();
        }
    }

    fn scrubber(&self) -> Scrubber {
        let known = lock(&self.known).clone();
        Scrubber::new(self.names.iter().chain(lock(&self.settings).redact.iter()).chain(known.iter()))
    }

    /// Reads the console names and IDs remembered so far (at launch).
    pub fn load_known(&self) {
        let path = self.paths.dir.join("names.json");
        let known: Vec<String> = std::fs::read_to_string(path).ok().and_then(|text| serde_json::from_str(&text).ok()).unwrap_or_default();
        *lock(&self.known) = known;
    }

    /// Remembers console names and IDs to scrub from every report from now on (and saves them, if any is new).
    pub fn remember<S: AsRef<str>>(&self, names: &[S]) {
        let mut known = lock(&self.known);
        let mut added = false;
        for name in names.iter().map(|n| n.as_ref().trim()).filter(|n| (3..=MAX_NAME).contains(&n.chars().count())) {
            match known.iter().position(|k| k == name) {
                // Seen again: now the most recent.
                Some(at) => {
                    let name = known.remove(at);
                    known.push(name);
                }
                None => {
                    known.push(name.to_string());
                    added = true;
                }
            }
        }
        let over = known.len().saturating_sub(KNOWN_KEPT);
        known.drain(..over);
        if added && let Err(error) = write_json(&self.paths.dir.join("names.json"), &json!(*known)) {
            log::warn!("Couldn't save the names reports leave out: {error}");
        }
    }

    /// Remembers the consoles in a native reply (discovery, the PSN list, a pairing): their names and IDs.
    pub fn remember_consoles(&self, reply: &Value) {
        fn collect(value: &Value, into: &mut Vec<String>) {
            match value {
                Value::Array(items) => items.iter().for_each(|item| collect(item, into)),
                Value::Object(fields) => {
                    for (key, field) in fields {
                        match field {
                            Value::String(text) if matches!(key.as_str(), "name" | "nickname" | "hostId" | "mac" | "duid") => {
                                into.push(text.clone());
                            }
                            _ => collect(field, into),
                        }
                    }
                }
                _ => {}
            }
        }
        let mut names = Vec::new();
        collect(reply, &mut names);
        self.remember(&names);
    }

    fn pending_crash(&self, id: &str) -> Result<PendingCrash, String> {
        let missing = || format!("No crash report {id} is waiting");
        if !is_crash_id(id) {
            return Err(missing());
        }
        let text = std::fs::read_to_string(self.pending_path(id)).map_err(|_| missing())?;
        serde_json::from_str(&text).map_err(error_text)
    }

    /// The report a request asks for, and the queued errors it carries. Of the crashes waiting, only the newest
    /// carries them: sent together, the others would send them again.
    pub fn build(&self, request: &ReportRequest) -> Result<(Built, Vec<Carried>), String> {
        let queued = self.errors.snapshot();
        let errors: Vec<ErrorEntry> = queued.iter().map(|(entry, _)| entry.clone()).collect();
        let scrubber = self.scrubber();
        let built = match request.kind {
            RequestKind::Crash => {
                let id = request.crash_id.as_deref().ok_or("A crash report needs the crash's id")?;
                let pending = self.pending_crash(id)?;
                let newest = self.pending_crashes().last().is_some_and(|(newest, _)| newest == id);
                let errors = if newest { errors.as_slice() } else { &[] };
                let contents = Contents { kind: Kind::Crash, description: None, crash: Some(&pending.crash), errors, log: &pending.log };
                build(&self.app, &contents, &scrubber)
            }
            RequestKind::Manual => {
                let log = self.log_tail(LOG_LINES);
                let contents =
                    Contents { kind: Kind::Manual, description: request.description.as_deref(), crash: None, errors: &errors, log: &log };
                build(&self.app, &contents, &scrubber)
            }
        };
        let carried = carried(&built, &queued);
        Ok((built, carried))
    }

    /// The report a request asks for, as it's shown: kept, so that sending it sends exactly this.
    pub fn preview(&self, request: &ReportRequest) -> Result<String, String> {
        let (built, carried) = self.build(request)?;
        let body = built.body.clone();
        let mut previews = lock(&self.previews);
        previews.push(Preview { request: request.clone(), built, carried });
        // The newest within the budget (always the one just made).
        let mut total = 0;
        let keep = previews.iter().rev().take_while(|p| {
            total += p.built.body.len();
            total <= PREVIEWS_KEPT
        });
        let keep = keep.count().max(1);
        let drop = previews.len() - keep;
        previews.drain(..drop);
        Ok(body)
    }

    /// Sends `built`; on success, the queued errors it carried leave the queue.
    fn post(&self, built: &Built, carried: &[Carried]) -> Result<String, SendError> {
        let url = self.endpoint.clone()?;
        let id = self.sender.send(&url, &built.body)?;
        self.errors.clear(carried);
        if let Err(error) = self.errors.save() {
            log::warn!("Couldn't save the queued errors: {error}");
        }
        Ok(id)
    }

    /// Sends a report the user saw: `shown`, the preview of `request`, byte for byte (what was logged or queued
    /// since isn't in it). Sent, it's sent once (a second send needs a new look); not sent, it can be tried again.
    /// A crash sent is no longer pending. The server's id for it.
    pub fn send(&self, request: &ReportRequest, shown: &str) -> Result<String, String> {
        let _one = lock(&self.sending);
        let is_shown = |p: &Preview| p.request == *request && p.built.body == shown;
        let found = lock(&self.previews).iter().rev().find(|p| is_shown(p)).map(|p| (p.built.clone(), p.carried.clone()));
        let (built, carried) = found.ok_or("the report changed since it was shown; look at it again")?;
        if let (RequestKind::Crash, Some(crash)) = (request.kind, &request.crash_id) {
            // Sent or dismissed meanwhile (the automatic mode): not again.
            self.pending_crash(crash)?;
        }
        let id = self.post(&built, &carried).map_err(|error| error.message)?;
        let mut previews = lock(&self.previews);
        if let Some(at) = previews.iter().rposition(is_shown) {
            previews.remove(at);
        }
        drop(previews);
        if let (RequestKind::Crash, Some(crash)) = (request.kind, &request.crash_id) {
            self.dismiss(crash)?;
        }
        log::info!("Sent a {} report ({id})", if request.kind == RequestKind::Crash { "crash" } else { "manual" });
        Ok(id)
    }

    /// Sends a pending crash as it is now (the automatic mode: nobody looks at it first).
    fn send_crash(&self, id: &str) -> Result<String, SendError> {
        let _one = lock(&self.sending);
        let (built, carried) = self.build(&ReportRequest { kind: RequestKind::Crash, crash_id: Some(id.into()), description: None })?;
        let sent = self.post(&built, &carried)?;
        self.dismiss(id)?;
        log::info!("Sent a crash report ({sent})");
        Ok(sent)
    }

    /// The crash is no longer pending, sent or not.
    pub fn dismiss(&self, id: &str) -> Result<(), String> {
        if !is_crash_id(id) {
            return Err(format!("No crash report {id} is waiting"));
        }
        match std::fs::remove_file(self.pending_path(id)) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error_text(error)),
            _ => Ok(()),
        }
    }

    /// Looks for crash reports again at each of [`RESCANS`] after `launch` (in [`Reports::tick`]).
    pub fn rescan_after(&self, launch: Instant) {
        *lock(&self.rescans) = RESCANS.iter().map(|after| launch + *after).collect();
    }

    /// The background loop's step: saves the queued errors, looks for crash reports again when it's time, and in
    /// the automatic mode (not while playing) sends what's pending: the crashes, then the queued errors at most
    /// every [`AUTO_EVERY`]. A failure waits as long; a report the server refuses for good isn't sent again (the
    /// crash is dismissed, the errors dropped).
    pub fn tick(&self, now: Instant, playing: bool) {
        if let Err(error) = self.errors.save() {
            log::warn!("Couldn't save the queued errors: {error}");
        }
        let rescan = {
            let mut rescans = lock(&self.rescans);
            let before = rescans.len();
            rescans.retain(|at| *at > now);
            rescans.len() != before
        };
        if rescan && let Err(error) = self.scan() {
            log::warn!("Couldn't look for crash reports: {error}");
        }
        if !lock(&self.settings).auto || playing {
            return;
        }
        let due = |at: Option<Instant>| at.is_none_or(|at| now >= at);
        if due(lock(&self.schedule).crashes) {
            // Each crash on its own: one that fails doesn't hold back the others.
            let mut failed = false;
            for (id, _) in self.pending_crashes() {
                match self.send_crash(&id) {
                    Ok(_) => {}
                    Err(error) if error.refused => {
                        log::warn!("The server refused the crash report {id} ({}): it won't be sent again", error.message);
                        self.dismiss(&id).unwrap_or_else(|error| log::warn!("Couldn't dismiss the crash report {id}: {error}"));
                    }
                    Err(error) => {
                        log::warn!("Couldn't send the crash report {id}: {}", error.message);
                        failed = true;
                    }
                }
            }
            lock(&self.schedule).crashes = failed.then_some(now + AUTO_EVERY);
        }
        let queued = self.errors.snapshot();
        if !queued.is_empty() && due(lock(&self.schedule).errors) {
            lock(&self.schedule).errors = Some(now + AUTO_EVERY);
            let _one = lock(&self.sending);
            let errors: Vec<ErrorEntry> = queued.iter().map(|(entry, _)| entry.clone()).collect();
            let log = self.log_tail(ERROR_LOG_LINES);
            let contents = Contents { kind: Kind::Error, description: None, crash: None, errors: &errors, log: &log };
            let built = build(&self.app, &contents, &self.scrubber());
            let carried = carried(&built, &queued);
            match self.post(&built, &carried) {
                Ok(id) => log::info!("Sent an error report ({id})"),
                Err(error) if error.refused => {
                    log::warn!("The server refused the error report ({}): its errors are dropped", error.message);
                    self.errors.clear(&carried);
                }
                Err(error) => log::warn!("Couldn't send the error report: {}", error.message),
            }
        }
    }
}

/// The reports the commands use (managed in `attach_reports`, built on test folders in tests).
pub struct ReportsHandle(pub &'static Reports);

fn reports<R: Runtime>(app: &AppHandle<R>) -> &'static Reports {
    app.state::<ReportsHandle>().0
}

/// The automatic mode and the strings to redact, from the UI (at launch and whenever they change).
#[tauri::command]
pub async fn reports_configure<R: Runtime>(app: AppHandle<R>, settings: ReportSettings) -> Result<(), String> {
    reports(&app).configure(settings);
    Ok(())
}

/// The crashes waiting to be sent, and how many errors are queued.
#[tauri::command]
pub async fn reports_pending<R: Runtime>(app: AppHandle<R>) -> Result<Value, String> {
    let reports = reports(&app);
    blocking(move || reports.pending()).await
}

/// The report exactly as it would be sent: `{"payload": "<pretty JSON>"}`.
#[tauri::command]
pub async fn report_preview<R: Runtime>(app: AppHandle<R>, request: ReportRequest) -> Result<Value, String> {
    let reports = reports(&app);
    let payload = blocking(move || reports.preview(&request)).await??;
    Ok(json!({"payload": payload}))
}

/// Sends a report the user saw (`payload`, its preview): `{"id": "<the server's id>"}`, or why it couldn't, as
/// the UI shows it.
#[tauri::command]
pub async fn report_send<R: Runtime>(app: AppHandle<R>, request: ReportRequest, payload: String) -> Result<Value, String> {
    let reports = reports(&app);
    match blocking(move || reports.send(&request, &payload)).await? {
        Ok(id) => Ok(json!({"id": id})),
        Err(error) => {
            log::warn!("Couldn't send the report: {error}");
            Err(format!("Couldn't send the report: {error}"))
        }
    }
}

/// Forgets a crash without sending it.
#[tauri::command]
pub async fn report_dismiss<R: Runtime>(app: AppHandle<R>, crash_id: String) -> Result<(), String> {
    let reports = reports(&app);
    blocking(move || reports.dismiss(&crash_id)).await?
}

/// Sets the reports up: the error queue's file, the crash reports macOS wrote since the last launch, the commands'
/// state, and the background loop (saving the queue; the automatic mode). Called from `main.rs` during setup, with
/// `PLAYFX_REPORTS_ENDPOINT`.
pub fn attach_reports<R: Runtime>(app: &AppHandle<R>, endpoint_env: Option<&str>) -> Result<(), String> {
    let path = app.path();
    let dir = path.app_data_dir().map_err(error_text)?.join("reports");
    // The App Store edition is sandboxed: macOS's .ips folder is out of its reach (and its name out of its binary).
    #[cfg(feature = "github")]
    let (crashes, source) = (path.home_dir().map_err(error_text)?.join("Library/Logs/DiagnosticReports"), CrashSource::Ips);
    #[cfg(not(feature = "github"))]
    let (crashes, source) = (dir.join("metrickit"), CrashSource::MetricKit);
    let paths = Paths { log: path.app_log_dir().map_err(error_text)?.join("playfx.log"), dir, crashes, source };
    let endpoint = endpoint(endpoint_env);
    match &endpoint {
        Ok(url) if url.as_str() != REPORTS_URL => log::warn!("Reports go to {url} ({ENDPOINT_ENV})"),
        Ok(_) => {}
        Err(error) => log::warn!("{error}"),
    }
    let app_info = AppInfo {
        version: app.package_info().version.to_string(),
        commit: crate::edition::EDITION.commit_label(crate::COMMIT),
        os: crate::macos_version(),
        model: hw_model(),
        arch: arch_name(std::env::consts::ARCH).into(),
    };
    let sender: &'static HttpSender = Box::leak(Box::new(HttpSender { timeout: SEND_TIMEOUT }));
    let reports: &'static Reports = Box::leak(Box::new(Reports::new(paths, &ERRORS, sender, endpoint, app_info, mac_names())));
    start(app, reports);
    Ok(())
}

/// Opens the queue, looks for crashes (now, and again a little later), puts `reports` behind the commands and starts the background loop.
pub fn start<R: Runtime>(app: &AppHandle<R>, reports: &'static Reports) {
    if let Err(error) = reports.errors.open(reports.paths.dir.join("errors.json")) {
        log::warn!("Couldn't read the queued errors (starting again empty): {error}");
    }
    reports.load_known();
    if let Err(error) = reports.scan() {
        log::warn!("Couldn't look for crash reports: {error}");
    }
    reports.rescan_after(Instant::now());
    app.manage(ReportsHandle(reports));
    let app = app.clone();
    std::thread::Builder::new()
        .name("reports".into())
        .spawn(move || {
            loop {
                std::thread::sleep(Duration::from_secs(2));
                // Nothing goes in the background while the UI is playing.
                reports.tick(Instant::now(), crate::is_playing(&app));
            }
        })
        .map(drop)
        .unwrap_or_else(|error| log::warn!("Couldn't start the reports loop: {error}"));
}

/// Remembers the consoles in a native reply (see [`Reports::remember_consoles`]), once reports are set up.
pub fn remember_consoles<R: Runtime>(app: &AppHandle<R>, reply: &Value) {
    if let Some(reports) = app.try_state::<ReportsHandle>() {
        reports.0.remember_consoles(reply);
    }
}

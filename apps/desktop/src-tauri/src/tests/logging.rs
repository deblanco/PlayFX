//! The whole path from a log entry to the reports' error queue, through the app's real logger (its levels, format
//! and targets) installed for the process as the log plugin installs it.

use serde_json::json;
use tauri::test::{mock_builder, mock_context, noop_assets};
use tauri_plugin_log::{Target, TargetKind};

use super::commands::invoke;
use crate::reports::ERRORS;
use crate::*;

#[test]
fn errors_from_rust_streamcore_and_the_web_ui_are_queued_once_and_warnings_are_not() {
    let dir = std::env::temp_dir().join(format!("playfx-log-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    // The plugin installs its logger as it's set up (once a process: no other test does it). The real ACL, so the web
    // UI's entries reach it through the command it's granted.
    let output = Target::new(TargetKind::Folder { path: dir.clone(), file_name: Some("playfx".into()) });
    let mut context = mock_context(noop_assets());
    let mut real: tauri::Context<tauri::test::MockRuntime> = tauri::generate_context!(test = true);
    std::mem::swap(context.runtime_authority_mut(), real.runtime_authority_mut());
    let app = with_commands(mock_builder()).plugin(log_builder([output]).build()).build(context).expect("mock app");

    log::error!("capture path: a Rust error");
    log::warn!("capture path: a Rust warning");
    on_native_log(3, c"video".as_ptr(), c"capture path: a StreamCore error".as_ptr());
    on_native_log(2, c"video".as_ptr(), c"capture path: a StreamCore warning".as_ptr());
    let location = "http://localhost:1420/src/core/logging.ts:46:3";
    invoke(&app, "plugin:log|log", json!({"level": 5, "message": "capture path: a web UI error", "location": location})).expect("logged");
    invoke(&app, "plugin:log|log", json!({"level": 4, "message": "capture path: a web UI warning", "location": location})).expect("logged");
    // As the updater plugin logs a check without network: logged, not queued.
    log::error!(target: "tauri_plugin_updater::updater", "capture path: failed to check for updates");

    // Other tests log meanwhile, into the same queue: only this test's entries count here.
    let queued: Vec<(String, String, u32)> = ERRORS
        .entries()
        .into_iter()
        .filter(|entry| entry.message.starts_with("capture path"))
        .map(|entry| (entry.source, entry.message, entry.count))
        .collect();
    assert_eq!(
        queued,
        [
            ("desktop_lib::tests::logging".into(), "capture path: a Rust error".into(), 1),
            ("streamcore::video".into(), "capture path: a StreamCore error".into(), 1),
            ("webview".into(), "capture path: a web UI error".into(), 1),
        ]
    );

    log::logger().flush();
    let file = std::fs::read_to_string(dir.join("playfx.log")).expect("the log file");
    for line in [
        "[ERROR][desktop_lib::tests::logging] capture path: a Rust error",
        "[WARN][desktop_lib::tests::logging] capture path: a Rust warning",
        "[WARN][streamcore::video] capture path: a StreamCore warning",
        &format!("[WARN][webview::{location}] capture path: a web UI warning"),
        "[ERROR][tauri_plugin_updater::updater] capture path: failed to check for updates",
    ] {
        assert!(file.contains(line), "{line} not in the log:\n{file}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

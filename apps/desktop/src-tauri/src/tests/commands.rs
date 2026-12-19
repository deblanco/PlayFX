use std::sync::mpsc;
use std::time::Duration;

use serde_json::{Value, json};
use tauri::test::{INVOKE_KEY, MockRuntime, get_ipc_response, mock_builder, mock_context, noop_assets};
use tauri::webview::InvokeRequest;
use tauri::{App, Listener, Manager, WebviewUrl, WebviewWindowBuilder};

use super::fake::FakeCore;
use crate::native::CoreHandle;
use crate::*;

const REDIRECT: &str = "https://remoteplay.dl.playstation.net/remoteplay/redirect";

/// Runs an async command to completion (they block on the native core).
pub(super) fn run<F: std::future::Future>(f: F) -> F::Output {
    tauri::async_runtime::block_on(f)
}

pub(super) fn mock(core: &'static FakeCore) -> App<MockRuntime> {
    let app = with_commands(mock_builder()).build(mock_context(noop_assets())).expect("mock app");
    app.manage(CoreHandle(core));
    app
}

/// A mock app that enforces the real app's ACL (build.rs's app manifest + capabilities/), so a command
/// the main window isn't granted is rejected here as it is in the shipped app.
pub(super) fn mock_with_acl(core: &'static FakeCore) -> App<MockRuntime> {
    let mut context = mock_context(noop_assets());
    let mut real: tauri::Context<MockRuntime> = tauri::generate_context!(test = true);
    std::mem::swap(context.runtime_authority_mut(), real.runtime_authority_mut());
    let app = with_commands(mock_builder()).build(context).expect("mock app");
    app.manage(CoreHandle(core));
    app
}

fn ok_reply() -> &'static FakeCore {
    FakeCore { reply: r#"{"ok":true}"#.into(), ..Default::default() }.leak()
}

fn err_reply() -> &'static FakeCore {
    FakeCore { reply: r#"{"error":"nope"}"#.into(), ..Default::default() }.leak()
}

/// Invokes `cmd` through the IPC layer, as the React UI does.
pub(super) fn invoke(app: &App<MockRuntime>, cmd: &str, args: Value) -> Result<Value, Value> {
    let webview = match app.get_webview_window("main") {
        Some(w) => w,
        None => WebviewWindowBuilder::new(app, "main", WebviewUrl::default()).build().expect("webview"),
    };
    get_ipc_response(
        &webview,
        InvokeRequest {
            cmd: cmd.into(),
            callback: tauri::ipc::CallbackFn(0),
            error: tauri::ipc::CallbackFn(1),
            url: "tauri://localhost".parse().unwrap(),
            body: tauri::ipc::InvokeBody::Json(args),
            headers: Default::default(),
            invoke_key: INVOKE_KEY.to_string(),
        },
    )
    .map(|body| body.deserialize::<Value>().expect("json body"))
}

#[test]
fn discover_replies_and_maps_errors() {
    let core = ok_reply();
    assert_eq!(run(discover(mock(core).handle().clone(), None)), Ok(json!({"ok": true})));
    assert_eq!(run(discover(mock(core).handle().clone(), Some(" 192.168.1.20 ".into()))), Ok(json!({"ok": true})));
    assert_eq!(core.calls(), ["discover 1500", "discover_host 192.168.1.20 1500"]);
    assert_eq!(run(discover(mock(core).handle().clone(), Some("ps5.local".into()))), Err("ps5.local isn't an IP address".into()));
    assert_eq!(run(discover(mock(err_reply()).handle().clone(), None)), Err("nope".into()));
}

#[test]
fn register_console_forwards_request_json() {
    let core = ok_reply();
    let app = mock(core);
    let request = json!({"address": "10.0.0.2", "ps5": true, "accountId": "x", "pin": "12345678"});
    assert_eq!(run(register_console(app.handle().clone(), request.clone())), Ok(json!({"ok": true})));
    assert_eq!(core.calls(), [format!("register {request}")]);
}

#[test]
fn wakeup_forwards_credentials() {
    let core = FakeCore { wakeup_ok: true, ..Default::default() }.leak();
    assert_eq!(run(wakeup(mock(core).handle().clone(), json!({"host": "h"}))), Ok(true));
    assert_eq!(core.calls(), [r#"wakeup {"host":"h"}"#]);
}

#[test]
fn start_stream_runs_session_start_on_main() {
    let core = ok_reply();
    let app = mock(core);
    assert_eq!(run(start_stream(app.handle().clone(), json!({"a": 1}))), Ok(json!({"ok": true})));
    assert_eq!(core.calls(), [r#"session_start {"a":1}"#]);
    assert_eq!(run(start_stream(mock(err_reply()).handle().clone(), json!({}))), Err("nope".into()));
}

#[test]
fn session_commands_reach_the_core() {
    let core = FakeCore::default().leak();
    let app = mock(core);
    assert_eq!(stop_stream(app.handle().clone()), Ok(()));
    assert_eq!(set_login_pin(app.handle().clone(), "1234".into()), Ok(()));
    assert_eq!(set_controller(app.handle().clone(), json!({"buttons": 1, "l2": 0, "r2": 0, "leftX": 0, "leftY": 0, "rightX": 0, "rightY": 0})), Ok(()));
    assert!(set_controller(app.handle().clone(), json!({"buttons": "x"})).is_err());
    assert_eq!(
        set_pointer_touch(app.handle().clone(), json!({"down": true, "x": 0.5, "y": 0.25, "pressed": false})),
        Ok(())
    );
    assert!(set_pointer_touch(app.handle().clone(), json!({"down": "yes"})).is_err());
    assert_eq!(keyboard_set_text(app.handle().clone(), "hello".into()), Ok(()));
    assert_eq!(keyboard_done(app.handle().clone(), true), Ok(()));
    assert_eq!(set_microphone(app.handle().clone(), true), Ok(()));
    assert_eq!(set_touchpad_touches(app.handle().clone(), false), Ok(()));
    assert_eq!(set_render_params(app.handle().clone(), json!({"upscaler": "metalfx"})), Ok(()));
    assert_eq!(
        set_render_params(app.handle().clone(), json!({"upscaler": "fsr"})),
        Err(r#"invalid picture settings: {"upscaler":"fsr"}"#.into())
    );
    assert_eq!(
        core.calls(),
        ["session_stop", "set_login_pin 1234", "set_controller 1", "set_pointer_touch true 0.5 0.25 false", "keyboard_set_text hello", "keyboard_done true", "set_microphone true",
         "set_touchpad_touches false",
         r#"set_render_params {"upscaler":"metalfx"}"#, r#"set_render_params {"upscaler":"fsr"}"#]
    );
}

#[test]
fn quitting_the_app_leaves_the_pads_quiet() {
    let core = FakeCore::default().leak();
    let app = mock(core);
    on_run_event(app.handle(), tauri::RunEvent::Ready);
    on_run_event(app.handle(), tauri::RunEvent::MainEventsCleared);
    assert!(core.calls().is_empty()); // only on exit
    on_run_event(app.handle(), tauri::RunEvent::Exit);
    assert_eq!(core.calls(), ["quiet_pads"]);
    // Before StreamCore is attached (no core managed yet): nothing to quiet, and no panic.
    let bare = with_commands(mock_builder()).build(mock_context(noop_assets())).expect("mock app");
    on_run_event(bare.handle(), tauri::RunEvent::Exit);
}

#[test]
fn renderer_status_reports_core_state() {
    let core =
        FakeCore { metalfx: true, mode: 0, gpu_ms: 2.5, ml: (true, true), interpolation: (true, false), stats: r#"{"active":true}"#.into(), ..Default::default() }
            .leak();
    assert_eq!(
        renderer_status(mock(core).handle().clone()),
        Ok(json!({
            "metalfxSupported": true, "activeMode": "bilinear", "gpuMs": 2.5, "mlSupported": true, "mlActive": true,
            "interpolationSupported": true, "interpolationActive": false, "hdrActive": false, "displayMs": 0.0, "shownFps": 0.0, "pacing": {"generatedFps": 0, "skippedFrames": 0, "skippedGenerated": 0, "missedInterpolations": 0, "delayMs": 0, "interpolation": "screen", "upscale": "notLarger", "ml": "off", "displayHz": 75, "streamFps": 60, "wifiStalls": false}, "stream": {"active": true}
        }))
    );
}

#[test]
fn on_main_runs_closure_and_returns_value() {
    let app = mock(FakeCore::default().leak());
    assert_eq!(on_main(app.handle(), || 41 + 1), Ok(42));
}

#[test]
fn psn_login_opens_sign_in_window() {
    let core = FakeCore {
        login_url: "https://my.account.sony.com/signin".into(),
        redirect_url: REDIRECT.into(),
        ..Default::default()
    }
    .leak();
    let app = mock(core);
    assert_eq!(psn_login(app.handle().clone()), Ok(()));
    assert!(app.get_webview_window(PSN_WINDOW).is_some());
    let window = app.get_webview_window(PSN_WINDOW).expect("sign-in window");
    window.navigate("https://my.account.sony.com/elsewhere".parse().expect("url")).expect("navigate");
    // A second call reuses the open window (restarting sign-in) instead of closing it and
    // rebuilding under the same label, which fails while the asynchronous close is pending.
    assert_eq!(psn_login(app.handle().clone()), Ok(()));
    let url = app.get_webview_window(PSN_WINDOW).expect("sign-in window").url().expect("url");
    assert_eq!(url.as_str(), "https://my.account.sony.com/signin");
}

#[test]
fn psn_tokens_status_and_sign_out() {
    let core = FakeCore { psn_signed_in: true, ..Default::default() }.leak();
    let app = mock(core);
    assert_eq!(run(psn_signed_in(app.handle().clone())), Ok(true));
    assert_eq!(run(psn_sign_out(app.handle().clone())), Ok(()));
    assert_eq!(core.calls(), ["psn_sign_out"]);
}

#[test]
fn pair_psn_forwards_the_request_and_cancel_reaches_the_core() {
    let core = ok_reply();
    let app = mock(core);
    let request = json!({"duid": "aa", "accountId": "AAAAAAAAAAA="});
    assert_eq!(run(pair_psn(app.handle().clone(), request.clone())), Ok(json!({"ok": true})));
    assert_eq!(run(cancel_psn_pair(app.handle().clone())), Ok(()));
    assert_eq!(core.calls(), [format!("psn_pair {request}"), "psn_pair_cancel".into()]);
    assert_eq!(run(pair_psn(mock(err_reply()).handle().clone(), request)), Err("nope".into()));
}

#[test]
fn psn_consoles_replies_or_maps_errors() {
    assert_eq!(run(psn_consoles(mock(ok_reply()).handle().clone())), Ok(json!({"ok": true})));
    assert_eq!(run(psn_consoles(mock(err_reply()).handle().clone())), Err("nope".into()));
}

#[test]
fn audio_output_commands() {
    let core = FakeCore::default().leak();
    let app = mock(core);
    assert_eq!(
        audio_devices(app.handle().clone()),
        Ok(json!([{"uid": "BuiltInSpeakerDevice", "name": "MacBook Pro Speakers"}]))
    );
    assert_eq!(set_audio_output(app.handle().clone(), json!({"volume": 0.5})), Ok(json!({"ok": true})));
    assert_eq!(core.calls(), [r#"set_audio_output {"volume":0.5}"#]);
}

#[test]
fn peer_wifi_commands() {
    let core = ok_reply();
    let app = mock(core);
    assert_eq!(peer_wifi_status(app.handle().clone()), Ok(json!({"state": "active"})));
    let pause = |app: &tauri::App<tauri::test::MockRuntime>, paused| {
        tauri::async_runtime::block_on(set_peer_wifi_paused(app.handle().clone(), paused))
    };
    assert_eq!(pause(&app, true), Ok(json!({"ok": true})));
    assert_eq!(core.calls(), ["set_peer_wifi_paused true"]);
    assert_eq!(pause(&mock(err_reply()), false), Err("nope".into()));
}

#[test]
fn secrets_go_through_the_native_store() {
    let core = FakeCore::default().leak();
    let app = mock(core);
    assert_eq!(run(secret_get(app.handle().clone(), "consoles".into())), Ok(json!({"value": null})));
    assert_eq!(run(secret_set(app.handle().clone(), "consoles".into(), "abc".into())), Ok(json!({"ok": true})));
    assert_eq!(run(secret_get(app.handle().clone(), "consoles".into())), Ok(json!({"value": "abc"})));
    assert_eq!(run(secret_remove(app.handle().clone(), "consoles".into())), Ok(()));
    assert_eq!(run(secret_get(app.handle().clone(), "consoles".into())), Ok(json!({"value": null})));
}

#[test]
fn diagnostics_and_detailed_logs() {
    let core = FakeCore::default().leak();
    let app = mock(core);
    set_detailed_logs(app.handle().clone(), true);
    assert_eq!(core.calls(), ["set_detailed_logs true"]);
    let report = diagnostics(app.handle().clone()).expect("diagnostics");
    assert!(report["os"].as_str().is_some_and(|os| os.starts_with("macOS")));
    assert_eq!(report["commit"], json!(EDITION.commit_label(COMMIT)));
    assert!(report["logFolder"].as_str().is_some_and(|dir| !dir.is_empty()));
    assert!(report["recentLog"].is_string());
}

#[test]
fn app_info_names_the_version_the_build_and_macos() {
    let app = mock(FakeCore::default().leak());
    let info = app_info(app.handle().clone());
    assert_eq!(info["appVersion"], json!(app.package_info().version.to_string()));
    assert_eq!(info["commit"], json!(EDITION.commit_label(COMMIT)));
    assert_eq!(info["edition"], json!(if cfg!(feature = "appstore") { "appStore" } else { "github" }));
    assert_eq!(info["os"], json!(macos_version()));
    // A commit hash, or "unknown" outside a git checkout; "+changes" for a tree that differs from it.
    let hash = COMMIT.trim_end_matches("+changes");
    assert!(hash == "unknown" || (hash.len() >= 7 && hash.chars().all(|c| c.is_ascii_hexdigit())), "{COMMIT}");
    assert_eq!(build_line("0.1.0", "e038cd8", "macOS 27.2"), "PlayFX 0.1.0 (e038cd8) on macOS 27.2");
    assert_eq!(
        build_line("0.1.0", &edition::Edition::AppStore.commit_label("e038cd8"), "macOS 27.2"),
        "PlayFX 0.1.0 (e038cd8, App Store) on macOS 27.2"
    );
}

/// The macOS version comes from the kern.osproductversion sysctl, as `sw_vers -productVersion` prints it.
#[test]
fn the_macos_version_is_read_without_starting_a_process() {
    assert_eq!(os_version_line("27.2"), "macOS 27.2");
    assert_eq!(os_version_line(" 14.7.1\n"), "macOS 14.7.1");
    assert_eq!(os_version_line(""), "macOS");
    let version = macos_version();
    let number = version.strip_prefix("macOS ").expect("a version");
    assert!(!number.is_empty() && number.chars().all(|c| c.is_ascii_digit() || c == '.'), "{version}");
    let sw_vers = std::process::Command::new("sw_vers").arg("-productVersion").output().expect("sw_vers");
    assert_eq!(number, String::from_utf8_lossy(&sw_vers.stdout).trim());
    assert_eq!(sysctl_text(c"playfx.no.such.sysctl"), "");
}

/// The two editions, through their values (each build is one of them; both are tested in every build).
#[test]
fn the_editions_name_themselves_label_the_commit_and_point_at_their_help() {
    use edition::Edition::{AppStore, GitHub};
    assert_eq!((GitHub.name(), AppStore.name()), ("github", "appStore"));
    assert_eq!(GitHub.commit_label("e038cd8+changes"), "e038cd8+changes");
    assert_eq!(AppStore.commit_label("e038cd8"), "e038cd8, App Store");
    assert_eq!(GitHub.help_url(), "https://deblanco.github.io/PlayFX/help/?edition=github");
    assert_eq!(AppStore.help_url(), "https://deblanco.github.io/PlayFX/help/?edition=app-store");
    assert!(AppStore.is_app_store() && !GitHub.is_app_store());
    assert_eq!(EDITION, if cfg!(feature = "appstore") { AppStore } else { GitHub });
    // Every label fits the reports Worker's 64-character limit on `commit`.
    assert!(AppStore.commit_label("unknown+changes").len() <= 64);
}

/// The UI says when it's playing; reports (and the GitHub edition's updates) read it.
#[test]
fn set_playing_is_kept_for_the_app() {
    let app = mock(FakeCore::default().leak());
    assert!(!is_playing(app.handle()));
    assert_eq!(invoke(&app, "set_playing", json!({"playing": true})), Ok(Value::Null));
    assert!(is_playing(app.handle()));
    set_playing(app.handle().clone(), false);
    assert!(!is_playing(app.handle()));
    // Before the commands are set up, nothing plays.
    let bare = mock_builder().build(mock_context(noop_assets())).expect("mock app");
    assert!(!is_playing(bare.handle()));
}

#[test]
fn only_localhost_may_use_http() {
    for url in ["http://127.0.0.1:9/x", "http://localhost/x", "http://[::1]:8/x"] {
        assert!(is_loopback(&url.parse().expect("url")), "{url}");
    }
    for url in ["http://10.0.0.1/x", "http://example.com/x", "file:///tmp/x"] {
        assert!(!is_loopback(&url.parse().expect("url")), "{url}");
    }
}

/// StreamCore must be built for this edition; a mismatch is logged as an error, and nothing else changes.
#[test]
fn a_streamcore_of_the_other_edition_is_reported() {
    for app_store_build in [false, true] {
        let core = FakeCore { app_store_build, crash_diagnostics_ok: true, ..Default::default() }.leak();
        let app = mock(core);
        check_edition(app.handle());
        // No reports set up (in the GitHub edition, macOS's .ips files are read instead): nothing is started.
        assert!(core.calls().is_empty(), "{:?}", core.calls());
    }
}

#[test]
fn toggle_fullscreen_needs_the_main_window() {
    let app = mock(FakeCore::default().leak());
    assert_eq!(toggle_fullscreen(app.handle().clone()), Err("no main window".into()));
    WebviewWindowBuilder::new(&app, "main", WebviewUrl::default()).build().expect("webview");
    assert!(toggle_fullscreen(app.handle().clone()).is_ok());
}

#[test]
fn psn_login_rejects_bad_login_url() {
    let core = FakeCore { login_url: "not a url".into(), ..Default::default() }.leak();
    let err = psn_login(mock(core).handle().clone()).unwrap_err();
    assert!(err.contains("relative URL"), "{err}");
}

/// Waits for the next "psn-account" payload.
fn psn_account_events(app: &App<MockRuntime>) -> mpsc::Receiver<Value> {
    let (tx, rx) = mpsc::channel();
    app.listen_any("psn-account", move |event| {
        let _ = tx.send(serde_json::from_str::<Value>(event.payload()).unwrap_or(Value::Null));
    });
    rx
}

#[test]
fn psn_navigation_allows_other_pages() {
    let core = FakeCore::default().leak();
    let app = mock(core);
    assert!(on_psn_navigation(app.handle(), REDIRECT, "https://my.account.sony.com/signin"));
    assert!(core.calls().is_empty());
}

#[test]
fn psn_navigation_to_redirect_emits_account_and_closes_window() {
    let core = FakeCore {
        login_url: "https://my.account.sony.com/signin".into(),
        redirect_url: REDIRECT.into(),
        reply: r#"{"accountId":"AAAA"}"#.into(),
        ..Default::default()
    }
    .leak();
    let app = mock(core);
    let events = psn_account_events(&app);
    psn_login(app.handle().clone()).unwrap();
    let url = format!("{REDIRECT}?code=abc");
    assert!(!on_psn_navigation(app.handle(), REDIRECT, &url));
    assert_eq!(events.recv_timeout(Duration::from_secs(5)), Ok(json!({"accountId": "AAAA"})));
    assert_eq!(core.calls(), [format!("psn_account_id {url}")]);
}

#[test]
fn finish_psn_login_emits_error_payload() {
    let app = mock(err_reply());
    let events = psn_account_events(&app);
    finish_psn_login(app.handle(), "u");
    assert_eq!(events.recv_timeout(Duration::from_secs(5)), Ok(json!({"error": "nope"})));
}

#[test]
fn on_stream_event_without_app_is_a_no_op() {
    let json = std::ffi::CString::new(r#"{"type":"connected"}"#).unwrap();
    on_stream_event(json.as_ptr());
}

#[test]
fn ipc_contract_matches_the_ui() {
    let core = FakeCore {
        reply: r#"{"ok":true}"#.into(),
        wakeup_ok: true,
        stats: r#"{"active":false}"#.into(),
        mode: -1,
        ..Default::default()
    }
    .leak();
    let app = mock(core);
    assert_eq!(invoke(&app, "discover", json!({})), Ok(json!({"ok": true})));
    assert_eq!(invoke(&app, "register_console", json!({"request": {"pin": "1"}})), Ok(json!({"ok": true})));
    assert_eq!(invoke(&app, "wakeup", json!({"credentials": {}})), Ok(json!(true)));
    assert_eq!(invoke(&app, "start_stream", json!({"request": {}})), Ok(json!({"ok": true})));
    assert_eq!(invoke(&app, "stop_stream", json!({})), Ok(Value::Null));
    assert_eq!(invoke(&app, "set_login_pin", json!({"pin": "1234"})), Ok(Value::Null));
    assert_eq!(
        invoke(&app, "set_controller", json!({"state": {"buttons": 3, "l2": 0, "r2": 0, "leftX": 0, "leftY": 0, "rightX": 0, "rightY": 0}})),
        Ok(Value::Null)
    );
    assert_eq!(invoke(&app, "set_render_params", json!({"params": {"sharpness": 0.5}})), Ok(Value::Null));
    assert_eq!(
        invoke(&app, "set_render_params", json!({"params": {"upscaler": "fsr"}})),
        Err(json!(r#"invalid picture settings: {"upscaler":"fsr"}"#))
    );
    assert_eq!(
        invoke(&app, "renderer_status", json!({})),
        Ok(json!({
            "metalfxSupported": false, "activeMode": "none", "gpuMs": 0.0, "mlSupported": false, "mlActive": false,
            "interpolationSupported": false, "interpolationActive": false, "hdrActive": false, "displayMs": 0.0, "shownFps": 0.0, "pacing": {"generatedFps": 0, "skippedFrames": 0, "skippedGenerated": 0, "missedInterpolations": 0, "delayMs": 0, "interpolation": "screen", "upscale": "notLarger", "ml": "off", "displayHz": 75, "streamFps": 60, "wifiStalls": false}, "stream": {"active": false}
        }))
    );
}

#[test]
fn ipc_rejects_missing_arguments() {
    let app = mock(FakeCore::default().leak());
    // Every command that takes arguments: malformed input from the web view is an error, never a panic.
    for cmd in [
        "register_console", "wakeup", "start_stream", "set_login_pin", "set_render_params", "set_controller",
        "set_pointer_touch", "keyboard_set_text", "keyboard_done", "set_microphone", "secret_get", "secret_set",
        "secret_remove", "set_audio_output", "set_detailed_logs", "pair_psn", "set_touchpad_touches",
        "set_playing", "reports_configure", "report_preview", "report_send", "report_dismiss",
        #[cfg(feature = "github")]
        "update_check",
        #[cfg(feature = "github")]
        "open_release_page",
    ] {
        let err = invoke(&app, cmd, json!({})).expect_err(cmd);
        assert!(err.as_str().is_some_and(|e| e.contains("missing required key")), "{cmd}: {err}");
    }
}

#[test]
fn ipc_psn_login_reports_bad_login_url() {
    let app = mock(FakeCore { login_url: "not a url".into(), ..Default::default() }.leak());
    assert_eq!(invoke(&app, "psn_login", json!({})), Err(json!("relative URL without a base")));
}

#[test]
fn ipc_psn_login_reuses_open_window() {
    let app = mock(FakeCore { login_url: "https://my.account.sony.com/signin".into(), ..Default::default() }.leak());
    assert_eq!(invoke(&app, "psn_login", json!({})), Ok(Value::Null));
    assert_eq!(invoke(&app, "psn_login", json!({})), Ok(Value::Null));
    assert!(app.get_webview_window(PSN_WINDOW).is_some());
}

/// Every other command the UI calls, through IPC with the argument names `src/core/core.ts` sends: the
/// generated wrappers decode them, so a renamed argument fails here, not at run time.
#[test]
fn ipc_reaches_every_command_with_the_uis_arguments() {
    let core = FakeCore { reply: r#"{"ok":true}"#.into(), psn_signed_in: true, stats: r#"{"active":false}"#.into(), ..Default::default() }.leak();
    let app = mock_with_acl(core);
    let ok = |cmd: &str, args: Value| -> Value {
        let reply = invoke(&app, cmd, args);
        assert!(reply.is_ok(), "{cmd}: {reply:?}");
        reply.unwrap_or_default()
    };
    ok("sleep_console", json!({}));
    ok("request_keyframe", json!({}));
    assert!(core.calls().contains(&"session_request_keyframe".to_string()));
    ok("discover", json!({"host": "10.0.0.5"}));
    assert!(core.calls().contains(&"session_sleep".to_string()));
    ok("set_pointer_touch", json!({"touch": {"down": true, "x": 0.5, "y": 0.25, "pressed": false}}));
    ok("keyboard_set_text", json!({"text": "hi"}));
    ok("keyboard_done", json!({"accept": true}));
    ok("set_microphone", json!({"on": false}));
    ok("set_touchpad_touches", json!({"on": true}));
    ok("set_detailed_logs", json!({"on": false}));
    ok("secret_set", json!({"key": "consoles", "value": "{}"}));
    ok("secret_get", json!({"key": "consoles"}));
    ok("secret_remove", json!({"key": "consoles"}));
    ok("audio_devices", json!({}));
    ok("peer_wifi_status", json!({}));
    ok("set_peer_wifi_paused", json!({"paused": false}));
    ok("set_audio_output", json!({"output": {"volume": 0.5}}));
    assert_eq!(ok("psn_signed_in", json!({})), json!(true));
    ok("psn_consoles", json!({}));
    ok("psn_sign_out", json!({}));
    ok("pair_psn", json!({"request": {"duid": "aa", "accountId": "AAAAAAAAAAA="}}));
    ok("cancel_psn_pair", json!({}));
    ok("diagnostics", json!({}));
    assert_eq!(ok("app_info", json!({}))["commit"], json!(EDITION.commit_label(COMMIT)));
    ok("open_help", json!({}));
    ok("open_community", json!({}));
    ok("open_local_network_settings", json!({}));
    let opened = super::OPENED.lock().expect("opened").clone();
    assert!(opened.contains(&EDITION.help_url().to_string()), "{opened:?}");
    assert!(opened.contains(&"https://discord.gg/yuSgts6Exx".to_string()), "{opened:?}");
    assert!(
        opened.contains(&"x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork".to_string()),
        "{opened:?}"
    );
    ok("toggle_fullscreen", json!({}));
    assert_eq!(ok("fullscreen_state", json!({})), json!(false));
    ok("set_playing", json!({"playing": true}));
    ok("set_playing", json!({"playing": false}));
    // The updates, with a fake updater and no stream running (the GitHub edition's only).
    #[cfg(feature = "github")]
    {
        let updates = super::fake::FakeUpdates::available("0.9.0").leak();
        app.manage(crate::updates::UpdatesHandle::new(updates, Ok(None)));
        assert_eq!(ok("update_check", json!({"automatic": false}))["status"], json!("available"));
        ok("update_install", json!({}));
        ok("update_restart", json!({}));
        ok("set_playing", json!({"playing": true}));
        assert_eq!(invoke(&app, "update_restart", json!({})), Err(json!(crate::updates::FINISH_PLAYING)));
        ok("set_playing", json!({"playing": false}));
        ok("open_release_page", json!({"version": "0.9.0"}));
        assert!(super::OPENED.lock().expect("opened").contains(&"https://github.com/deblanco/PlayFX/releases/tag/v0.9.0".to_string()));
    }
    // The reports, on test folders with a fake sender (more in tests/reports.rs).
    let _folders = super::reports::managed(&app);
    ok("reports_configure", json!({"settings": {"auto": false, "redact": ["Living Room"]}}));
    assert_eq!(ok("reports_pending", json!({})), json!({"crashes": [], "errors": 0}));
    let shown = ok("report_preview", json!({"request": {"kind": "manual", "description": "froze"}}))["payload"].clone();
    assert!(shown.is_string());
    assert_eq!(ok("report_send", json!({"request": {"kind": "manual", "description": "froze"}, "payload": shown})), json!({"id": "id-1"}));
    ok("report_dismiss", json!({"crashId": "PlayFX-2026-12-18-112233"}));
}

/// StreamCore's log entries land in the app's log under `streamcore::<area>`.
#[test]
fn native_log_entries_reach_the_rust_log() {
    let (area, message) = (std::ffi::CString::new("input").unwrap(), std::ffi::CString::new("pad attached").unwrap());
    on_native_log(2, area.as_ptr(), message.as_ptr()); // no logger in tests: must not panic
    let _plugin = log_plugin::<MockRuntime>();
}

/// The App Store edition: no update commands at all, and StreamCore's crash diagnostics write into the reports'
/// MetricKit inbox.
#[cfg(feature = "appstore")]
#[test]
fn the_app_store_edition_has_no_updates_and_takes_crashes_from_metrickit() {
    let app = mock_with_acl(FakeCore::default().leak());
    for cmd in ["update_check", "update_install", "update_restart", "update_set_playing", "open_release_page"] {
        let err = invoke(&app, cmd, json!({"automatic": false, "version": "0.9.0", "playing": true})).expect_err(cmd);
        assert!(err.as_str().is_some_and(|e| e.contains("not found") || e.contains("not allowed")), "{cmd}: {err}");
    }
    // Reports set up first, on a MetricKit inbox: StreamCore is told where it is.
    let core = FakeCore { app_store_build: true, crash_diagnostics_ok: true, ..Default::default() }.leak();
    let app = mock(core);
    let _folders = super::reports::managed_inbox(&app);
    check_edition(app.handle());
    let inbox = app.state::<reports::ReportsHandle>().0.paths.crashes.display().to_string();
    assert!(inbox.ends_with("crashes"), "{inbox}");
    assert_eq!(core.calls(), [format!("start_crash_diagnostics {inbox}")]);
    // It couldn't start: said, nothing else.
    let failing = FakeCore { app_store_build: true, ..Default::default() }.leak();
    let app = mock(failing);
    let _folders = super::reports::managed_inbox(&app);
    check_edition(app.handle());
    assert_eq!(failing.calls().len(), 1);
    // Reports on .ips files, or not set up: nothing to start.
    let ips = FakeCore { app_store_build: true, ..Default::default() }.leak();
    let app = mock(ips);
    let _folders = super::reports::managed(&app);
    check_edition(app.handle());
    check_edition(mock(ips).handle());
    assert!(ips.calls().is_empty(), "{:?}", ips.calls());
}

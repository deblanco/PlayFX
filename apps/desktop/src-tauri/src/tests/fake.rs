use std::sync::Mutex;

use crate::native::NativeCore;

/// A scripted `NativeCore` that records every call.
#[derive(Default)]
pub struct FakeCore {
    /// Returned by discover / register / psn_account_id / session_start.
    pub reply: String,
    pub login_url: String,
    pub redirect_url: String,
    pub wakeup_ok: bool,
    pub psn_signed_in: bool,
    /// Reply to psn_access_token.
    pub psn_token: String,
    pub metalfx: bool,
    pub mode: i32,
    pub gpu_ms: f64,
    pub ml: (bool, bool),
    pub interpolation: (bool, bool),
    pub hdr: bool,
    pub display_ms: f64,
    pub shown_fps: f64,
    pub stats: String,
    /// Replies to session_stats before `stats`, one each (a stream that starts or ends meanwhile).
    pub stats_first: Mutex<std::collections::VecDeque<String>>,
    /// What `is_app_store_build` answers (StreamCore built for the App Store edition).
    pub app_store_build: bool,
    /// What `start_crash_diagnostics` answers.
    pub crash_diagnostics_ok: bool,
    pub calls: Mutex<Vec<String>>,
    pub secrets: Mutex<std::collections::HashMap<String, String>>,
}

impl FakeCore {
    pub fn leak(self) -> &'static FakeCore {
        Box::leak(Box::new(self))
    }

    pub fn calls(&self) -> Vec<String> {
        self.calls.lock().unwrap().clone()
    }

    fn log(&self, call: String) {
        self.calls.lock().unwrap().push(call);
    }
}

impl NativeCore for FakeCore {
    fn discover(&self, timeout_ms: i32) -> String {
        self.log(format!("discover {timeout_ms}"));
        self.reply.clone()
    }
    fn register(&self, request: &str) -> String {
        self.log(format!("register {request}"));
        self.reply.clone()
    }
    fn wakeup(&self, credentials: &str) -> bool {
        self.log(format!("wakeup {credentials}"));
        self.wakeup_ok
    }
    fn psn_login_url(&self) -> String {
        self.login_url.clone()
    }
    fn psn_redirect_url(&self) -> String {
        self.redirect_url.clone()
    }
    fn psn_account_id(&self, redirect: &str) -> String {
        self.log(format!("psn_account_id {redirect}"));
        self.reply.clone()
    }
    fn set_detailed_logs(&self, on: bool) {
        self.log(format!("set_detailed_logs {on}"));
    }
    fn psn_signed_in(&self) -> bool {
        self.psn_signed_in
    }
    fn peer_wifi_status(&self) -> String {
        r#"{"state":"active"}"#.into()
    }
    fn set_peer_wifi_paused(&self, paused: bool) -> String {
        self.log(format!("set_peer_wifi_paused {paused}"));
        self.reply.clone()
    }
    fn audio_devices(&self) -> String {
        r#"[{"uid":"BuiltInSpeakerDevice","name":"MacBook Pro Speakers"}]"#.into()
    }
    fn set_audio_output(&self, request: &str) -> String {
        self.log(format!("set_audio_output {request}"));
        r#"{"ok":true}"#.into()
    }
    fn secret_get(&self, key: &str) -> String {
        self.log(format!("secret_get {key}"));
        self.secrets.lock().unwrap().get(key).map_or_else(|| r#"{"value":null}"#.into(), |v| format!(r#"{{"value":"{v}"}}"#))
    }
    fn secret_set(&self, key: &str, value: &str) -> String {
        self.secrets.lock().unwrap().insert(key.into(), value.into());
        r#"{"ok":true}"#.into()
    }
    fn secret_remove(&self, key: &str) {
        self.secrets.lock().unwrap().remove(key);
    }
    fn psn_consoles(&self) -> String {
        self.reply.clone()
    }
    fn psn_access_token(&self) -> String {
        self.psn_token.clone()
    }
    fn psn_sign_out(&self) {
        self.log("psn_sign_out".into());
    }
    fn psn_pair(&self, request: &str) -> String {
        self.log(format!("psn_pair {request}"));
        self.reply.clone()
    }
    fn psn_pair_cancel(&self) {
        self.log("psn_pair_cancel".into());
    }
    fn is_app_store_build(&self) -> bool {
        self.app_store_build
    }
    fn start_crash_diagnostics(&self, dir: &str) -> bool {
        self.log(format!("start_crash_diagnostics {dir}"));
        self.crash_diagnostics_ok
    }
    fn session_start(&self, request: &str) -> String {
        self.log(format!("session_start {request}"));
        self.reply.clone()
    }
    fn discover_host(&self, host: &str, timeout_ms: i32) -> String {
        self.log(format!("discover_host {host} {timeout_ms}"));
        self.reply.clone()
    }
    fn session_request_keyframe(&self) {
        self.log("session_request_keyframe".into());
    }
    fn latency_test(&self, trials: i32) -> String {
        self.log(format!("latency_test {trials}"));
        r#"{"trials":3,"answered":3,"medianMs":48.5}"#.into()
    }
    fn session_sleep(&self) {
        self.log("session_sleep".into());
    }
    fn session_stop(&self) {
        self.log("session_stop".into());
    }
    fn quiet_pads(&self) {
        self.log("quiet_pads".into());
    }
    fn set_login_pin(&self, pin: &str) {
        self.log(format!("set_login_pin {pin}"));
    }
    fn set_controller(&self, state: crate::native::ControllerState) {
        self.log(format!("set_controller {}", state.buttons));
    }
    fn keyboard_set_text(&self, text: &str) {
        self.log(format!("keyboard_set_text {text}"));
    }
    fn set_microphone(&self, on: bool) {
        self.log(format!("set_microphone {on}"));
    }
    fn keyboard_done(&self, accept: bool) {
        self.log(format!("keyboard_done {accept}"));
    }
    fn set_pointer_touch(&self, t: crate::native::PointerTouch) {
        self.log(format!("set_pointer_touch {} {} {} {}", t.down, t.x, t.y, t.pressed));
    }
    fn set_touchpad_touches(&self, on: bool) {
        self.log(format!("set_touchpad_touches {on}"));
    }
    fn set_render_params(&self, params: &str) -> bool {
        self.log(format!("set_render_params {params}"));
        !params.contains("fsr")
    }
    fn metalfx_supported(&self) -> bool {
        self.metalfx
    }
    fn gpu_milliseconds(&self) -> f64 {
        self.gpu_ms
    }
    fn ml_status(&self) -> (bool, bool) {
        self.ml
    }
    fn display_milliseconds(&self) -> f64 {
        self.display_ms
    }
    fn shown_fps(&self) -> f64 {
        self.shown_fps
    }
    fn pacing_stats(&self) -> String {
        r#"{"generatedFps":0,"skippedFrames":0,"skippedGenerated":0,"missedInterpolations":0,"delayMs":0,"interpolation":"screen","upscale":"notLarger","ml":"off","displayHz":75,"streamFps":60,"wifiStalls":false}"#.into()
    }
    fn hdr_active(&self) -> bool {
        self.hdr
    }
    fn interpolation_status(&self) -> (bool, bool) {
        self.interpolation
    }
    fn active_mode(&self) -> i32 {
        self.mode
    }
    fn session_stats(&self) -> String {
        self.stats_first.lock().unwrap().pop_front().unwrap_or_else(|| self.stats.clone())
    }
}

/// A scripted updater that records every call.
#[cfg(feature = "github")]
#[derive(Default)]
pub struct FakeUpdates {
    /// What check finds (None: up to date).
    pub found: Option<crate::updates::Available>,
    pub check_error: Option<String>,
    pub download_error: Option<String>,
    pub install_error: Option<String>,
    /// Runs once, in the middle of the download (Play pressed meanwhile).
    pub during_download: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    pub calls: Mutex<Vec<String>>,
}

#[cfg(feature = "github")]
impl FakeUpdates {
    pub fn available(version: &str) -> Self {
        Self {
            found: Some(crate::updates::Available { version: version.into(), current_version: "0.1.0".into() }),
            ..Default::default()
        }
    }

    pub fn leak(self) -> &'static FakeUpdates {
        Box::leak(Box::new(self))
    }

    pub fn calls(&self) -> Vec<String> {
        self.calls.lock().unwrap().clone()
    }

    fn log(&self, call: String) {
        self.calls.lock().unwrap().push(call);
    }
}

#[cfg(feature = "github")]
impl crate::updates::Updates for FakeUpdates {
    fn check(&self, endpoint: Option<tauri::Url>) -> Result<Option<crate::updates::Available>, String> {
        self.log(format!("check {}", endpoint.map_or("default".into(), |url| url.to_string())));
        self.check_error.clone().map_or_else(|| Ok(self.found.clone()), Err)
    }
    /// 1000 bytes in 10 chunks, the size known, the last one reported twice.
    fn download(&self, progress: &mut dyn FnMut(u64, Option<u64>)) -> Result<Vec<u8>, String> {
        self.log("download".into());
        for done in (100..=1000).step_by(100).chain([1000]) {
            progress(done, Some(1000));
            if done == 500
                && let Some(meanwhile) = self.during_download.lock().unwrap().take()
            {
                meanwhile();
            }
        }
        self.download_error.clone().map_or_else(|| Ok(b"update".to_vec()), Err)
    }
    fn install(&self, bytes: &[u8]) -> Result<(), String> {
        self.log(format!("install {}", String::from_utf8_lossy(bytes)));
        self.install_error.clone().map_or_else(|| Ok(()), Err)
    }
    fn restart(&self) {
        self.log("restart".into());
    }
}

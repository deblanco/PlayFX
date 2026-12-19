fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        link_streamcore();
    }
    embed_commit();
    // The app's own commands are access-controlled like plugin ones: only windows granted them (the main
    // window, capabilities/default.json) can call them. The PSN sign-in window shows Sony's site and must
    // never reach secret_get or start_stream.
    tauri_build::try_build(tauri_build::Attributes::new().app_manifest(tauri_build::AppManifest::new().commands(&[
        "discover",
        "register_console",
        "wakeup",
        "psn_login",
        "start_stream",
        "stop_stream",
        "sleep_console",
        "request_keyframe",
        "set_login_pin",
        "set_controller",
        "set_pointer_touch",
        "set_touchpad_touches",
        "keyboard_set_text",
        "keyboard_done",
        "set_microphone",
        "secret_get",
        "audio_devices",
        "peer_wifi_status",
        "set_peer_wifi_paused",
        "set_audio_output",
        "secret_set",
        "secret_remove",
        "set_render_params",
        "toggle_fullscreen",
        "fullscreen_state",
        "psn_signed_in",
        "psn_consoles",
        "psn_sign_out",
        "pair_psn",
        "cancel_psn_pair",
        "set_detailed_logs",
        "open_logs_folder",
        "open_help",
        "open_community",
        "open_local_network_settings",
        "diagnostics",
        "app_info",
        "renderer_status",
        "update_check",
        "update_install",
        "update_restart",
        "set_playing",
        "open_release_page",
        "reports_configure",
        "reports_pending",
        "report_preview",
        "report_send",
        "report_dismiss",
    ])))
    .expect("tauri build");
}

/// The commit the app is built from, as `PLAYFX_COMMIT` (short hash, "+changes" when the tree differs from it;
/// "unknown" outside a git checkout), so the Diagnostics panel, the log and a bug report name the exact code.
fn embed_commit() {
    let git = |args: &[&str]| {
        std::process::Command::new("git")
            .args(args)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
    };
    let commit = git(&["rev-parse", "--short=7", "HEAD"]).unwrap_or_else(|| "unknown".into());
    let changed = git(&["status", "--porcelain", "--untracked-files=no"]).is_some_and(|s| !s.is_empty());
    println!("cargo:rustc-env=PLAYFX_COMMIT={commit}{}", if changed { "+changes" } else { "" });
    // Again after a commit or checkout (the reflog moves with both).
    if let Some(dir) = git(&["rev-parse", "--absolute-git-dir"]) {
        println!("cargo:rerun-if-changed={dir}/logs/HEAD");
        println!("cargo:rerun-if-changed={dir}/index");
    }
}

/// Compiles and links the shared Swift core (Metal/MetalFX renderer, the PlayFX protocol engine).
fn link_streamcore() {
    let pkg = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../packages/streamcore");
    // swift-rs builds Swift in its debug configuration whenever Cargo's DEBUG is true, and the release profile's line
    // tables (kept for the dSYM) make it true. A release build's Swift stays optimized; SwiftPM still emits its debug
    // info, so StreamCore's frames symbolicate too.
    if std::env::var("PROFILE").as_deref() == Ok("release") {
        // SAFETY: nothing else in the build script runs yet, so nothing reads the environment meanwhile.
        unsafe { std::env::set_var("DEBUG", "false") };
    }
    // The edition reaches Swift through the environment (swift-rs passes no compiler flags): Package.swift defines
    // APPSTORE when PLAYFX_APPSTORE=1. Cargo builds each feature set in its own OUT_DIR, so the editions' Swift builds
    // never share a folder.
    println!("cargo:rerun-if-env-changed=PLAYFX_APPSTORE");
    // SAFETY: as above, nothing else in the build script reads the environment meanwhile.
    if std::env::var_os("CARGO_FEATURE_APPSTORE").is_some() {
        unsafe { std::env::set_var("PLAYFX_APPSTORE", "1") };
    } else {
        unsafe { std::env::remove_var("PLAYFX_APPSTORE") };
    }
    swift_rs::SwiftLinker::new("13.0").with_package("StreamCore", &pkg).link();

    // A static Swift library doesn't carry its link settings; repeat Package.swift's here. libopus is compiled into
    // the StreamCore archive (Sources/CLibopus), so there's nothing of it to link.
    // Swift runtime (libswift_Concurrency etc.) ships with macOS under /usr/lib/swift.
    println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");
    for fw in [
        "Security", "Metal", "MetalKit", "MetalFX", "QuartzCore", "VideoToolbox", "CoreMedia", "CoreVideo",
        "AVFoundation", "GameController", "CoreImage", "IOKit", "MetricKit", "SystemConfiguration", "CoreFoundation",
    ] {
        println!("cargo:rustc-link-lib=framework={fw}");
    }
}

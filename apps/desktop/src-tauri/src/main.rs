// Prevents additional console window on Windows in release, DO NOT REMOVE!!
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

//! The app's entry point: builds it on the real window system and attaches StreamCore. It only runs
//! against a real window, so it stays a thin adapter over the library, where the logic is tested.

use desktop_lib::reports;
#[cfg(feature = "github")]
use desktop_lib::updates;

fn main() {
    #[cfg(feature = "github")]
    let endpoint = std::env::var(updates::ENDPOINT_ENV).ok();
    let reports_endpoint = std::env::var(reports::ENDPOINT_ENV).ok();
    #[cfg_attr(not(feature = "github"), allow(unused_mut))]
    let mut context = tauri::generate_context!();
    #[cfg(feature = "github")]
    updates::configure_updater(&mut context, endpoint.as_deref());
    let builder = tauri::Builder::default().plugin(desktop_lib::log_plugin());
    // The App Store edition has no updater: the App Store updates it.
    #[cfg(feature = "github")]
    let builder = builder.plugin(updates::updater_plugin());
    desktop_lib::with_commands(builder)
        .setup(move |app| {
            #[cfg(feature = "github")]
            updates::attach_updates(app.handle(), endpoint.as_deref());
            // Before StreamCore: the App Store edition's crash diagnostics go into the reports' inbox.
            reports::attach_reports(app.handle(), reports_endpoint.as_deref())?;
            desktop_lib::attach_streamcore(app)
        })
        .build(context)
        .expect("error while building tauri application")
        .run(desktop_lib::on_run_event);
}

// Typed Up for Windows: lives in the tray; the window shows when it is opened, and closing it only
// hides it — the app keeps running, as the Mac app does in the menu bar.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod audio;
mod cleanup;
mod detect;
mod diagnostics;
mod import;
mod meetings;
mod microphone;
mod models;
mod recorder;
mod recordings;
mod settings;
mod transcription;
mod updates;
mod worker;
mod writer;

use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Manager, WindowEvent};
use tauri_plugin_autostart::{MacosLauncher, ManagerExt};
use tauri_plugin_log::{RotationStrategy, Target, TargetKind, TimezoneStrategy};
use typedup_core::language::tr;

/// What the sign-in entry passes: started by Windows, so no window — only the tray icon.
const BACKGROUND: &str = "--background";

/// How much the app's own code (and its windows' scripts) writes into the log; the libraries write Info.
// shortcut: Debug for the first weeks of Windows testers (2026-11-30); lower to Info once their reports go quiet.
pub const OWN_LOG_LEVEL: log::LevelFilter = log::LevelFilter::Debug;

/// Why this run ends, for its last log line (`ended`); unset: Windows or something else asked.
static QUITTING: std::sync::Mutex<&str> = std::sync::Mutex::new("");

/// Lies in the app's folder while it runs. Found at a start: the run before ended without its last
/// log line (a crash, a kill, power lost, or Windows ending it without a word).
fn running_marker(app: &AppHandle) -> Option<std::path::PathBuf> {
    app.path().app_config_dir().ok().map(|dir| dir.join("running"))
}

/// This run's start: says how the last one ended, and leaves the marker.
pub fn mark_running(app: &AppHandle) {
    let Some(marker) = running_marker(app) else { return };
    if marker.exists() {
        // Windows' uptime tells a restart of the computer from a crash of the app.
        let up = unsafe { windows_sys::Win32::System::SystemInformation::GetTickCount64() } / 60_000;
        log::warn!("[app] the last run ended without its exit line (a crash, a kill or power lost); Windows up {up} min");
    }
    let _ = marker.parent().map(std::fs::create_dir_all);
    if let Err(error) = std::fs::write(&marker, b"") {
        log::warn!("[app] running marker: {error}");
    }
}

/// The run's last log line; the marker goes, so the next start knows it ended as it should.
pub fn ended(app: &AppHandle, why: &str) {
    log::info!("[app] quitting: {why}");
    log::logger().flush();
    if let Some(marker) = running_marker(app) {
        let _ = std::fs::remove_file(marker);
    }
}

/// The tray icon's menu in the language in use.
pub fn tray_menu(app: &AppHandle) -> tauri::Result<Menu<tauri::Wry>> {
    let item = |id: &str, text: &str| MenuItem::with_id(app, id, text, true, None::<&str>);
    Menu::with_items(
        app,
        &[&item("open", tr("Open Typed Up"))?, &item("settings", tr("Settings…"))?, &item("quit", tr("Quit Typed Up"))?],
    )
}

fn show_main(app: &AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.show();
        let _ = window.unminimize();
        let _ = window.set_focus();
    }
}

fn main() {
    // `--mcp` and `--meetings`: the recordings for Claude, Cursor and a terminal (`meetings.rs`).
    // Known by the first argument only, so before every mode that looks at all of them: words to
    // search for (`--meetings search --transcribe-worker`) start nothing else.
    if let Some(code) = meetings::run_if_asked() {
        std::process::exit(code);
    }
    // A transcription process (`worker.rs`) does its one job and leaves, before anything of the app.
    if let Some(code) = worker::run_if_asked() {
        std::process::exit(code);
    }
    tauri::Builder::default()
        // First of all: a second launch only brings the running copy's window forward — unless it
        // is the sign-in entry, which never opens the window.
        .plugin(tauri_plugin_single_instance::init(|app, args, _cwd| {
            let background = args.iter().any(|arg| arg == BACKGROUND);
            log::info!("[app] a second launch{} went to this copy", if background { " (background)" } else { "" });
            if !background {
                show_main(app);
            }
        }))
        .plugin(
            // %LOCALAPPDATA%\app.typedup.windows\logs\typedup.log, and the two before it (10 MB each, a
            // day of calls and more): Settings → Help → Diagnostics saves them all in one file.
            tauri_plugin_log::Builder::new()
                .clear_targets() // the default's second file ("Typed Up.log") is not wanted
                .target(Target::new(TargetKind::Stdout))
                .target(Target::new(TargetKind::LogDir { file_name: Some(diagnostics::LOG_NAME.into()) }))
                .max_file_size(10_000_000)
                .rotation_strategy(RotationStrategy::KeepSome(2))
                .timezone_strategy(TimezoneStrategy::UseLocal) // the rotated files' names; after it, the line's format
                .format(|out, message, record| {
                    let now = TimezoneStrategy::UseLocal.get_now();
                    let offset = now.offset();
                    out.finish(format_args!(
                        "{} {:02}:{:02}:{:02}.{:03} {:+03}:{:02} {:<5} {}: {message}",
                        now.date(),
                        now.hour(),
                        now.minute(),
                        now.second(),
                        now.millisecond(),
                        offset.whole_hours(),
                        offset.minutes_past_hour().abs(),
                        record.level(),
                        record.target()
                    ))
                })
                .level(log::LevelFilter::Info)
                .level_for("typedup", OWN_LOG_LEVEL)
                .level_for("typedup_core", OWN_LOG_LEVEL)
                .level_for(tauri_plugin_log::WEBVIEW_TARGET, OWN_LOG_LEVEL)
                .build(),
        )
        .plugin(tauri_plugin_autostart::init(MacosLauncher::LaunchAgent, Some(vec![BACKGROUND])))
        .plugin(tauri_plugin_updater::Builder::new().build())
        .invoke_handler(tauri::generate_handler![
            settings::settings,
            settings::set_open_at_login,
            settings::set_update_automatically,
            settings::update_action,
            settings::open_settings,
            detect::call_status,
            detect::stop_recording,
            detect::start_recording,
            settings::language,
            settings::set_language,
            settings::set_auto_capture,
            settings::set_auto_transcribe,
            settings::set_vocabulary,
            settings::set_built_in_graphics,
            settings::set_delete_after_days,
            settings::choose_recordings_folder,
            settings::use_default_folder,
            recordings::recordings,
            recordings::open_transcript,
            recordings::transcript_text,
            recordings::export_transcript,
            recordings::retry_transcript,
            recordings::stop_transcript,
            recordings::retry_model,
            recordings::open_recordings_folder,
            import::transcribe_a_file,
            diagnostics::save_diagnostics,
            diagnostics::open_log_folder,
            microphone::microphones,
            microphone::set_microphone,
            microphone::test_microphone,
            microphone::stop_microphone_test,
        ])
        .setup(|app| {
            // A panic goes to the log too: a window app has no console to print it on.
            // Then Windows' own handling as before (the default hook).
            let default_hook = std::panic::take_hook();
            std::panic::set_hook(Box::new(move |info| {
                let thread = std::thread::current();
                log::error!("[app] panic on thread {}: {info}", thread.name().unwrap_or("unnamed"));
                log::logger().flush();
                default_hook(info);
            }));
            settings::choose_language(app.handle());
            app.manage(detect::Status::default());
            // The queue first: a finished recording goes to it.
            app.manage(transcription::start(app.handle()));
            app.manage(recorder::start(app.handle()));
            app.manage(updates::Updates::new(settings::load(app.handle()).update_automatically));
            TrayIconBuilder::with_id("main")
                .icon(app.default_window_icon().cloned().expect("the bundle carries an icon"))
                .tooltip("Typed Up")
                .menu(&tray_menu(app.handle())?)
                .show_menu_on_left_click(false)
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "open" => show_main(app),
                    "settings" => settings::show(app),
                    "quit" => {
                        *QUITTING.lock().unwrap() = "Quit in the tray";
                        app.exit(0)
                    }
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        ..
                    } = event
                    {
                        show_main(tray.app_handle());
                    }
                })
                .build(app)?;

            // A new installation starts with Windows, as on the Mac; Settings can turn it off.
            let marker = app.path().app_config_dir()?.join("first-run-done");
            if !marker.exists() {
                if let Err(error) = app.autolaunch().enable() {
                    log::warn!("[app] open at login: {error}");
                }
                std::fs::create_dir_all(app.path().app_config_dir()?)?;
                std::fs::write(&marker, b"")?;
            }

            // After an update the old copy's word beats the arguments the installer passed on.
            let background = match updates::restarted_after_update(app.handle()) {
                Some(window) => !window,
                None => std::env::args().any(|arg| arg == BACKGROUND),
            };
            log::info!(
                "[app] started {}{} on {}, {}",
                app.package_info().version,
                if background { " in the background" } else { "" },
                diagnostics::windows_version(),
                std::env::consts::ARCH
            );
            mark_running(app.handle());
            if !background {
                show_main(app.handle());
            }
            updates::start(app.handle());
            detect::start(app.handle());
            cleanup::start(app.handle());
            Ok(())
        })
        .on_window_event(|window, event| {
            // Closing the main window leaves the app in the tray, ready for the next call.
            if let WindowEvent::CloseRequested { api, .. } = event {
                if window.label() == "main" {
                    let _ = window.hide();
                    api.prevent_close();
                }
            }
            // Files dropped on the main window: "Transcribe a file…" without the dialog.
            if let WindowEvent::DragDrop(tauri::DragDropEvent::Drop { paths, .. }) = event {
                if window.label() == "main" {
                    import::import(window.app_handle(), paths.clone());
                }
            }
        })
        .build(tauri::generate_context!())
        .expect("Typed Up could not start")
        // Quitting (the tray, signing out, shutting down) finishes the recording's file first.
        .run(|app, event| {
            if let tauri::RunEvent::Exit = event {
                recorder::finish(app);
                let why = *QUITTING.lock().unwrap();
                use windows_sys::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_SHUTTINGDOWN};
                let why = match why {
                    "" if unsafe { GetSystemMetrics(SM_SHUTTINGDOWN) } != 0 => "Windows is signing out or shutting down",
                    "" => "asked to quit (not from the tray)",
                    why => why,
                };
                ended(app, why);
            }
        });
}

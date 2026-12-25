mod collab;
mod collab_window;
mod commands;
mod connection_report;
mod device_identity;
mod direct;
mod engine;
mod engine_output;
mod engine_user;
mod error;
mod exam_guard;
mod fec_health;
mod file_transfer;
mod login_item;
mod machine_info;
mod models;
mod problem_report;
mod relay;
mod running_apps;
mod session_quality;
mod sharing_engine;
mod storage;
mod tray;
mod updater;
mod voice;
mod voice_window;
mod wake_on_lan;
mod windows_uac;

use engine::EngineManager;
use tauri::Manager;

/// Starts the native Sanser desktop shell and blocks until its event loop exits.
///
/// # Errors
///
/// Returns an error when Tauri cannot initialize or run the application.
pub fn run() -> Result<(), Box<dyn std::error::Error>> {
    #[cfg(debug_assertions)]
    eprintln!("Sanser lifecycle: process started");
    let mut context = tauri::generate_context!();
    if cfg!(target_os = "windows") {
        tray::configure_background_timers(context.config_mut());
    }
    let builder = tauri::Builder::default();
    // Register before every other plugin and before setup creates the tray or
    // webview. A desktop shortcut restores the existing background process.
    #[cfg(windows)]
    let builder = builder.plugin(tauri_plugin_single_instance::init(|app, _, _| {
        #[cfg(debug_assertions)]
        eprintln!("Sanser lifecycle: second launch received");
        tray::show_main(app);
    }));
    builder
        .plugin(tauri_plugin_process::init())
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_updater::Builder::new().build())
        .manage(EngineManager::default())
        .manage(voice_window::VoiceWindowState::default())
        .manage(collab_window::OverlayState::default())
        .manage(commands::P2pSessionManager::default())
        .manage(relay::RelayManager::default())
        .manage(exam_guard::ExamGuard::default())
        .setup(|app| {
            if cfg!(target_os = "windows") {
                tray::install(app)?;
                // Started by the login item: stay in the tray until opened.
                if login_item::launched_at_login()
                    && let Some(window) = app.get_webview_window("main")
                {
                    let _ = window.hide();
                }
            }
            login_item::refresh();
            exam_guard::cleanup_stale_network();
            #[cfg(debug_assertions)]
            eprintln!("Sanser lifecycle: setup completed");
            Ok(())
        })
        .on_window_event(app_window_event)
        .invoke_handler(app_invoke)
        .build(context)?
        .run(|app, event| {
            // A student cannot leave an exam by quitting (Cmd+Q, Dock, tray).
            if let tauri::RunEvent::ExitRequested { api, .. } = &event
                && app.state::<exam_guard::ExamGuard>().locked()
            {
                api.prevent_exit();
                tray::show_main(app);
                return;
            }
            if matches!(event, tauri::RunEvent::Exit) {
                // Explicit exit (including an updater restart) must stop
                // sidecars before Tauri terminates the process. Drop alone is
                // not sufficient when the event loop calls process::exit.
                for kind in [models::EngineKind::Host, models::EngineKind::Client] {
                    app.state::<relay::RelayManager>().stop_for_engine(kind);
                    if let Err(error) = app.state::<EngineManager>().stop(kind) {
                        eprintln!("Unable to stop Sanser engine on exit: {error}");
                    }
                }
                exam_guard::stop_network_block();
            }
        });
    Ok(())
}

fn app_window_event(window: &tauri::Window, event: &tauri::WindowEvent) {
    voice_window::window_event(window, event);
    if window.label() == "main"
        && let tauri::WindowEvent::CloseRequested { api, .. } = event
        && window.state::<exam_guard::ExamGuard>().locked()
    {
        api.prevent_close();
        return;
    }
    #[cfg(debug_assertions)]
    if matches!(event, tauri::WindowEvent::CloseRequested { .. }) {
        eprintln!("Sanser lifecycle: close event label={}", window.label());
    }
    if cfg!(target_os = "windows")
        && window.label() == "main"
        && let tauri::WindowEvent::CloseRequested { api, .. } = event
    {
        // Keep the webview, host polling and native engines alive. The
        // tray is installed before this handler can hide the window.
        api.prevent_close();
        #[cfg(debug_assertions)]
        eprintln!("Sanser lifecycle: hide requested");
        // Leave the native close callback before changing WebView2's
        // visibility, which can synchronously send more window events.
        let window = window.clone();
        tauri::async_runtime::spawn(async move {
            if let Err(error) = window.hide() {
                eprintln!("Unable to hide Sanser in the system tray: {error}");
            }
            #[cfg(debug_assertions)]
            eprintln!("Sanser lifecycle: hide queued");
        });
    }
}

fn app_invoke(invoke: tauri::ipc::Invoke<tauri::Wry>) -> bool {
    let label = invoke.message.webview_ref().label();
    let command = invoke.message.command();
    if !voice_window::allowed_app_command(label, command)
        && !collab_window::allowed_app_command(label, command)
    {
        invoke
            .resolver
            .reject("This command is unavailable in voice controls");
        return true;
    }
    let handler: fn(tauri::ipc::Invoke<tauri::Wry>) -> bool = tauri::generate_handler![
        updater::check_update_via_github,
        login_item::login_item_status,
        login_item::set_login_item,
        windows_uac::windows_uac_status,
        windows_uac::configure_windows_uac,
        commands::get_runtime_status,
        running_apps::list_running_apps,
        running_apps::list_open_windows,
        exam_guard::exam_guard_apply,
        exam_guard::exam_guard_report,
        exam_guard::exam_guard_stop,
        exam_guard::exam_capture_screen,
        machine_info::machine_info,
        device_identity::get_device_identity,
        device_identity::get_login_device,
        commands::load_preferences,
        commands::save_preferences,
        commands::report_startup,
        commands::secure_get,
        commands::blocked_apps_trusted,
        commands::protect_blocked_apps,
        commands::secure_set,
        commands::secure_delete,
        commands::get_local_route_address,
        commands::launch_engine,
        commands::stop_engine,
        commands::set_viewer_audio,
        commands::session_user_capabilities,
        commands::session_displays,
        commands::select_session_display,
        commands::session_user_action,
        commands::session_file_status,
        commands::session_file_action,
        commands::set_group_voice,
        commands::get_group_voice_status,
        voice_window::open_voice_window,
        collab_window::collab_snapshot,
        collab_window::collab_post,
        collab_window::collab_set_annotations,
        collab_window::open_annotation_overlay,
        collab_window::close_annotation_overlay,
        collab_window::set_annotation_pen,
        collab_window::annotation_overlay_poll,
        collab_window::annotation_overlay_stroke,
        collab_window::annotation_overlay_pen_off,
        collab_window::annotation_overlay_status,
        voice_window::take_voice_window_grant,
        voice_window::voice_window_ready,
        voice_window::stop_voice_sharing,
        commands::sharing_engine_add_peer,
        commands::sharing_engine_remove_peer,
        commands::sharing_engine_peer_status,
        commands::get_engine_status,
        commands::route_recovery_plan,
        commands::export_diagnostics,
        commands::create_problem_report,
        commands::start_session_recording,
        commands::stop_session_recording,
        commands::session_recording_status,
        commands::open_recordings_folder,
        commands::open_problem_report_folder,
        commands::open_github_issue,
        commands::p2p_stop,
        commands::p2p_gather,
        commands::p2p_punch,
        relay::relay_start,
        relay::relay_peer_failure,
        relay::relay_stop,
        wake_on_lan::get_wake_on_lan_interfaces,
        wake_on_lan::send_wake_on_lan
    ];
    handler(invoke)
}

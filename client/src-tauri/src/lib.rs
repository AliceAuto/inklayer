//! Tauri 2.0 shell: protocol registration, single-instance wake, deep-link
//! forwarding into the webview.
//!
//! Cold start: the deep-link plugin's JS `getCurrent()` returns the launch URL.
//! Warm start: the plugin's `onOpenUrl` handler fires; a second process launch
//! is collapsed by `tauri-plugin-single-instance`, whose argv is forwarded as a
//! DOM event the frontend already listens for.

#[cfg(desktop)]
use tauri::Manager;

#[cfg(desktop)]
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem, Submenu};

/// Dispatch a deep link into the webview as a DOM CustomEvent.
#[cfg(desktop)]
fn forward_to_webview(window: &tauri::WebviewWindow, url: &str) {
    let escaped = serde_json::to_string(url).unwrap_or_else(|_| "\"\"".to_string());
    let script = format!(
        "window.dispatchEvent(new CustomEvent('inklayer:deep-link', {{ detail: {{ url: {escaped} }} }}));"
    );
    if let Err(error) = window.eval(&script) {
        eprintln!("failed to forward deep link: {error}");
    }
}

#[cfg(desktop)]
fn focus_window(window: &tauri::WebviewWindow) {
    let _ = window.unminimize();
    let _ = window.show();
    let _ = window.set_focus();
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let mut builder = tauri::Builder::default();

    // Register single-instance first so a second launch never initializes the
    // webview before the running instance has a chance to consume its argv.
    #[cfg(desktop)]
    {
        builder = builder.plugin(tauri_plugin_single_instance::init(|app, argv, _cwd| {
            if let Some(url) = argv
                .into_iter()
                .find(|argument| argument.starts_with("vesselpdf://") || argument.starts_with("inklayer://"))
            {
                if let Some(window) = app.get_webview_window("main") {
                    focus_window(&window);
                    forward_to_webview(&window, &url);
                }
            }
        }));

        // Native menu bar: removes the "browser tab" feel and gives desktop
        // users the expected File/View/Help structure with accelerators.
        builder = builder
            .menu(|app| {
                let library =
                    MenuItem::with_id(app, "library", "文档库", true, Some("CmdOrCtrl+B"))?;
                let shortcuts =
                    MenuItem::with_id(app, "shortcuts", "键盘快捷键", true, Some("F1"))?;
                let theme =
                    MenuItem::with_id(app, "theme", "切换深浅色", true, Some("CmdOrCtrl+Shift+L"))?;
                let about = MenuItem::with_id(app, "about", "关于 Vessel PDF", true, None::<&str>)?;
                let close = PredefinedMenuItem::close_window(app, Some("关闭窗口"))?;
                let quit = PredefinedMenuItem::quit(app, Some("退出 Vessel PDF"))?;

                let file = Submenu::with_items(app, "文件", true, &[&library, &close, &quit])?;
                let view = Submenu::with_items(app, "视图", true, &[&theme, &shortcuts])?;
                let help = Submenu::with_items(app, "帮助", true, &[&about])?;
                Menu::with_items(app, &[&file, &view, &help])
            })
            .on_menu_event(|app, event| {
                let id = event.id().as_ref();
                if let Some(window) = app.get_webview_window("main") {
                    let payload = serde_json::to_string(id).unwrap_or_else(|_| "\"\"".to_string());
                    let script = format!(
                        "window.dispatchEvent(new CustomEvent('inklayer:menu', {{ detail: {{ id: {payload} }} }}));"
                    );
                    if let Err(error) = window.eval(&script) {
                        eprintln!("failed to forward menu event: {error}");
                    }
                    if matches!(id, "library" | "shortcuts" | "about") {
                        focus_window(&window);
                    }
                }
            });
    }

    builder = builder.plugin(tauri_plugin_deep_link::init());

    builder
        .setup(|app| {
            #[cfg(mobile)]
            let _ = app;
            #[cfg(desktop)]
            {
                use tauri_plugin_deep_link::DeepLinkExt;
                // Registers the scheme at runtime for dev builds; installers
                // perform the same registration on the target machine.
                let _ = app.deep_link().register("vesselpdf");
                let handle = app.handle().clone();
                app.deep_link().on_open_url(move |event| {
                    if let Some(url) = event.urls().first() {
                        let url = url.to_string();
                        if let Some(window) = handle.get_webview_window("main") {
                            focus_window(&window);
                            forward_to_webview(&window, &url);
                        }
                    }
                });
            }
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running Vessel PDF");
}

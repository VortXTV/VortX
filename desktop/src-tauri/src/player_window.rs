// Desktop pinning belongs to the existing main player window. The renderer can
// report eligibility through core events but cannot request a level change.
mod policy;
use policy::{Action, Policy, Window};
use std::{
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tauri::{
    menu::{CheckMenuItem, Menu, Submenu},
    AppHandle, Listener, Manager, WebviewWindow, Wry,
};

impl Window for WebviewWindow {
    fn eligible(&self, native: u64) -> bool {
        self.url().is_ok_and(|url| {
            url.scheme() == "https"
                && url.host_str() == Some("web.vortx.tv")
                && url.port().is_none()
                && url.username().is_empty()
                && url.password().is_none()
                && url.fragment().is_some_and(|route| {
                    [
                        "/detail/movie/",
                        "/detail/series/",
                        "/watch/movie/",
                        "/watch/series/",
                    ]
                    .iter()
                    .any(|prefix| route.strip_prefix(prefix).is_some_and(|id| !id.is_empty()))
                })
        }) && crate::player::owns_window(native)
    }

    fn top(&self) -> Option<bool> {
        self.is_always_on_top().ok()
    }

    fn set_top(&self, value: bool) -> bool {
        self.set_always_on_top(value).is_ok()
    }
}

struct MenuState {
    item: CheckMenuItem<Wry>,
    policy: Policy,
    watch: Option<Arc<()>>,
}

// Only keep a timer while this menu owns a window level. A check must run
// independently of the renderer, including while it is stalled or disappearing.
fn watch(app: AppHandle) -> Option<Arc<()>> {
    let token = Arc::new(());
    let live = Arc::downgrade(&token);
    std::thread::Builder::new()
        .spawn(move || {
            while live.strong_count() > 0 {
                std::thread::sleep(Duration::from_secs(1));
                if live.strong_count() == 0 || !dispatch(&app, Action::Check) {
                    break;
                }
            }
        })
        .ok()?;
    Some(token)
}

fn dispatch(app: &AppHandle, action: Action) -> bool {
    let handle = app.clone();
    app.run_on_main_thread(move || {
        let Some(state) = handle.try_state::<Mutex<MenuState>>() else {
            return;
        };
        let Some(window) = handle.get_webview_window("main") else {
            return;
        };
        let Ok(mut state) = state.lock() else { return };
        if matches!(action, Action::Click) && state.watch.is_none() {
            state.watch = watch(handle.clone());
            if state.watch.is_none() {
                let _ = state.item.set_checked(false);
                let _ = state.item.set_enabled(false);
                return;
            }
        }
        let (enabled, checked) = state.policy.update(action, Instant::now(), &window);
        if !checked {
            state.watch = None;
        }
        if state.item.is_enabled().ok() != Some(enabled) {
            let _ = state.item.set_enabled(enabled);
        }
        if state.item.is_checked().ok() != Some(checked) {
            let _ = state.item.set_checked(checked);
        }
    })
    .is_ok()
}

pub fn stop(app: &AppHandle) {
    dispatch(app, Action::Stop);
}
pub fn reload(app: &AppHandle) {
    dispatch(app, Action::Reload);
}

pub fn install(app: &tauri::App) -> tauri::Result<()> {
    // Do not offer a menu on unsupported windowing systems (including Wayland).
    let Some(window) = app.get_webview_window("main") else {
        return Ok(());
    };
    if crate::main_window_handle(app.handle()).is_none() || window.top().is_none() {
        return Ok(());
    }
    let item = CheckMenuItem::new(app, "Keep player on top", false, false, None::<&str>)?;
    let player = Submenu::with_items(app, "Player", true, &[&item])?;
    if let Some(menu) = app.menu() {
        menu.append(&player)?;
    } else {
        app.set_menu(Menu::with_items(app, &[&player])?)?;
    }
    app.manage(Mutex::new(MenuState {
        item: item.clone(),
        policy: Policy::default(),
        watch: None,
    }));
    app.on_menu_event(move |app, event| {
        if event.id() == item.id() {
            dispatch(app, Action::Click);
        }
    });
    let handle = app.handle().clone();
    app.listen("vortx://player-window", move |event| {
        if let Ok(data) = serde_json::from_str::<[u64; 3]>(event.payload()) {
            dispatch(&handle, Action::Signal(data));
        }
    });
    Ok(())
}

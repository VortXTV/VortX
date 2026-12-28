//! Embedded mpv (libmpv) player for the desktop app.
//!
//! WHY mpv on desktop. The frontend's first player was a webview `<video>` (see the old
//! `openPlayer` in src/main.ts): the OS WebView2/WebKitGTK pipeline plays plain H.264/AAC fine but
//! is unreliable for HEVC and Dolby Vision (no DV layer handling, spotty HEVC on Windows without the
//! paid HEVC extension). mpv is the same player the Apple apps use (libmpv / MPVKit there), so this
//! gives desktop the same broad-codec, DV-aware playback. We spawn the standalone `mpv` BINARY as a
//! child process (the Tauri/Rust twin of the macOS app's child-process model) and drive it over
//! mpv's JSON IPC, rather than linking libmpv directly. The current secure path is deliberately
//! narrower: native playback accepts only the exact numeric-loopback torrent route on Unix. Remote
//! media stays in the platform webview until the bundled runtime is attested, and Windows native
//! playback stays disabled until named-pipe reads can be bounded.
//!
//! HONEST DV NOTE. mpv on desktop does DV-AWARE TONEMAPPING, NOT true Dolby Vision passthrough.
//! With `vo=gpu-next` + libplacebo, mpv reads the DV RPU and tonemaps the HDR image for the display;
//! it does not emit a DV bitstream to a DV-capable TV/monitor the way an AVPlayer/hardware DV path
//! would. So a DV title plays and looks right (HDR tonemapped), but this is not certified DV
//! passthrough. Document this expectation rather than implying parity with hardware DV.
//!
//! TORRENT GATE. The web client (webapp/src/lib/desktop.ts) only builds a loopback
//! `http://127.0.0.1:<port>/<hash>/<idx>` URL once the shell has reported the in-process VortX
//! streaming server's address. `mpv_play` re-checks the URL against that exact authority, which this
//! process bound itself, so no other process holding some port can satisfy the gate.
//!
//! How it's wired: the frontend calls the `mpv_play` / typed transport / `mpv_stop` Tauri commands
//! (see lib.rs). `mpv_play` spawns mpv bound to a borderless child window (`--wid=<handle>` when a
//! parent is available, else its own window) with an IPC server, waits for the socket, then sends
//! `loadfile`. Subsequent pause/seek transport goes through narrow Rust commands. A same-binary
//! supervisor owns mpv directly: explicit stop closes its ownership pipe, and app crash or SIGKILL
//! produces the same EOF, so the helper kills and waits mpv before exiting. A generation-owned
//! monitor also corrects `Playing` if mpv crashes on its own.

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use once_cell::sync::Lazy;
use serde::Serialize;
use serde_json::{json, Value};
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

use crate::child_supervisor::SupervisedChild;

pub(crate) mod replay;
pub(crate) mod sound;

/// The latest resume position accepted from the web client (one week), so a malformed value cannot
/// reach mpv's command line.
const MAX_START_SECONDS: f64 = 7.0 * 24.0 * 60.0 * 60.0;

/// How long to wait for mpv to create its IPC server socket after spawn before giving up. mpv opens
/// the socket within tens of ms once the process is up; this is a generous ceiling so a slow cold
/// start (first-run shader cache, AV scan) still connects.
const IPC_CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
/// Poll cadence while waiting for the socket to appear.
const IPC_CONNECT_POLL: Duration = Duration::from_millis(50);
/// Per-command IPC read/write timeout, so a wedged mpv can't hang a Tauri command thread forever.
const IPC_IO_TIMEOUT: Duration = Duration::from_millis(2000);
/// One command may receive async events before its reply, but the entire exchange is capped so a
/// peer cannot stream unbounded data into memory.
const IPC_RESPONSE_LIMIT: usize = 64 * 1024;

/// App-owned media trust policy. These arguments are passed after ordinary playback tuning and are
/// never sourced from user configuration. If a packaged mpv does not recognize one, mpv exits
/// instead of silently continuing with unknown certificate behavior.
const REQUIRED_MPV_SECURITY_ARGS: [&str; 8] = [
    "--no-config",
    "--load-scripts=no",
    // The built-in download hook is independent of external scripts. VortX supplies media URLs.
    "--no-ytdl",
    "--resume-playback=no",
    "--tls-verify=yes",
    "--stream-lavf-o=tls_verify=1,reconnect=1,reconnect_streamed=1,reconnect_delay_max=7",
    "--demuxer-lavf-o=tls_verify=1",
    "--demuxer-lavf-propagate-opts=yes",
];

/// Observable player state surfaced to the frontend via `mpv_status`. An enum so illegal states
/// (e.g. "playing" with no child) are unrepresentable, matching server.rs's ServerState shape.
#[derive(Debug, Clone, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum PlayerState {
    /// No mpv running. `reason` is the last stop/idle detail, for diagnostics.
    Idle {
        reason: String,
        #[serde(rename = "sessionId", skip_serializing_if = "Option::is_none")]
        session_id: Option<String>,
    },
    /// mpv spawned and the IPC socket is connected; transport commands will reach it.
    Playing,
    /// mpv failed to spawn or its IPC never came up. `reason` explains why, for the empty-state UI.
    Failed { reason: String },
}

/// The running mpv child plus the path to its IPC endpoint (unix socket / windows named pipe).
struct Player {
    supervisor: Arc<Mutex<Option<SupervisedChild>>>,
    generation: u64,
    embedded: bool,
    // A single IPC sample spans multiple property reads. A seek on this same file invalidates it.
    seek_revision: u64,
    seeks_pending: usize,
    replay: Arc<replay::State>,
    ipc_path: PathBuf,
    /// Owns and removes the securely-created Unix IPC directory. Windows named pipes have no
    /// filesystem directory, so this remains None there.
    _ipc_directory: Option<tempfile::TempDir>,
}

static PLAYER: Lazy<Mutex<Option<Player>>> = Lazy::new(Default::default);
/// Serializes the complete native play/stop transition, including helper spawn, parking, IPC
/// readiness, error cleanup, and teardown. Recovering poison preserves ownership after a panic.
static PLAYER_LIFECYCLE: Lazy<Mutex<()>> = Lazy::new(Default::default);
static NEXT_PLAYER_GENERATION: AtomicU64 = AtomicU64::new(1);
static STATE: Lazy<RwLock<PlayerState>> = Lazy::new(|| {
    RwLock::new(PlayerState::Idle {
        reason: "not started".to_owned(),
        session_id: None,
    })
});

fn set_state(state: PlayerState) {
    if let Ok(mut guard) = STATE.write() {
        *guard = state;
    }
}

// ---- Playback-progress reporting (Continue Watching / resume) -----------------------------------
//
// This samples mpv's position over the IPC we already have and hands it to the web client, which
// records Continue Watching and resume through the VortX account with the same rules as its in-page
// player. player.rs stays decoupled from the window: lib.rs registers a sink closure at startup.

/// Forwards a sampled position (generation, time_ms, duration_ms). None until lib.rs registers it.
type ProgressSink = Box<dyn Fn(u64, u64, u64) + Send + Sync>;
static PROGRESS_SINK: Lazy<RwLock<Option<ProgressSink>>> = Lazy::new(Default::default);
/// Guards the single long-lived reporter thread so it is spawned at most once.
static REPORTER_STARTED: AtomicBool = AtomicBool::new(false);
/// Sampling cadence. Continue Watching only needs a coarse position; a tight loop would spam the
/// engine (and the IPC). Matches the Apple apps' periodic report, not a per-frame update.
const PROGRESS_POLL: Duration = Duration::from_secs(5);

/// Register the progress sink. Called once from lib.rs at startup.
pub fn set_progress_sink(sink: ProgressSink) {
    if let Ok(mut guard) = PROGRESS_SINK.write() {
        *guard = Some(sink);
    }
}

/// Start the single background thread that, while mpv is Playing, samples its position every
/// `PROGRESS_POLL` and forwards it to the sink. Idempotent (a second call is a no-op).
pub fn start_progress_reporter() {
    if REPORTER_STARTED.swap(true, Ordering::SeqCst) {
        return;
    }
    std::thread::spawn(|| loop {
        std::thread::sleep(PROGRESS_POLL);
        if matches!(status(), PlayerState::Playing) {
            report_position_now();
        }
    });
}

/// Sample mpv once and forward the position to the sink. A no-op when nothing is playing, the position
/// is still null during load, or the duration is unknown (so a 0-duration report never lands).
fn report_position_now() {
    let Some((generation, revision, path)) = PLAYER.lock().ok().and_then(|guard| {
        let player = guard.as_ref().filter(|p| p.seeks_pending == 0)?;
        Some((
            player.generation,
            player.seek_revision,
            player.ipc_path.clone(),
        ))
    }) else {
        return;
    };
    // The seek command may return before mpv has left the old clock.
    if revision != 0 {
        let seeking = send_ipc(&path, &json!({ "command": ["get_property", "seeking"] }));
        if seeking.ok().and_then(|reply| reply["data"].as_bool()) != Some(false) {
            return;
        }
    }
    let sample = crate::playback_contract::position(
        |name| {
            let reply = send_ipc(&path, &json!({ "command": ["get_property", name] })).ok()?;
            reply.get("data").and_then(Value::as_f64)
        },
        || {
            PLAYER.lock().is_ok_and(|guard| {
                guard.as_ref().is_some_and(|player| {
                    player.generation == generation && player.seek_revision == revision
                })
            })
        },
    );
    if let Some((time_ms, duration_ms)) = sample {
        publish_position(generation, revision, time_ms, duration_ms);
    }
}

fn publish_position(generation: u64, revision: u64, time_ms: u64, duration_ms: u64) {
    // Sampling and enqueue are separate. A seek can complete even while we wait for the sink.
    // The sink only queues the frontend event. Do not call back into the player or read mpv here.
    let Ok(guard) = PROGRESS_SINK.read() else {
        return;
    };
    let Some(sink) = guard.as_ref() else { return };
    let Ok(parked) = PLAYER.lock() else { return };
    if parked.as_ref().is_some_and(|player| {
        player.generation == generation
            && player.seek_revision == revision
            && player.seeks_pending == 0
    }) {
        sink(generation, time_ms, duration_ms);
    }
}

/// Current player state, cloned for the Tauri command layer.
pub fn status() -> PlayerState {
    STATE
        .read()
        .ok()
        .map(|g| g.clone())
        .unwrap_or(PlayerState::Failed {
            reason: "status lock poisoned".to_owned(),
        })
}

/// Zero denotes the in-page video. A separate player window must never pin the shell.
pub(crate) fn owns_window(generation: u64) -> bool {
    PLAYER.lock().is_ok_and(|guard| match guard.as_ref() {
        None => generation == 0 && !matches!(status(), PlayerState::Playing),
        Some(player) => {
            player.embedded
                && player.generation == generation
                && matches!(status(), PlayerState::Playing)
        }
    })
}

/// Read one fixed set of properties over a short-lived connection. A caller can
/// name its session, never a property, transport address or command. In particular
/// the device name, file path, user metadata and mpv replies stay in this process.
pub(crate) fn details_for(session: &str, meters: bool) -> Option<Value> {
    let owner = || {
        let guard = PLAYER.lock().ok()?;
        let current = guard.as_ref()?;
        (current.generation.to_string() == session && current.seeks_pending == 0)
            .then(|| (current.seek_revision, current.ipc_path.clone()))
    };
    let captured = owner()?;
    let deadline = Instant::now() + Duration::from_millis(700);
    let mut stream = try_connect(&captured.1).ok()?;
    configure_ipc_deadline_mode(&stream).ok()?;
    let mut details = json!({});
    let mut position = None;
    let live = [
        "time-pos",
        "demuxer-cache-state",
        "cache-speed",
        "estimated-vf-fps",
        "mistimed-frame-count",
        "vo-delayed-frame-count",
        "avsync",
    ];
    for (id, key) in [
        "file-format",
        "video-format",
        "video-params",
        "video-out-params",
        "hwdec-current",
        "container-fps",
        "current-vo",
        "display-fps",
        "audio-codec-name",
        "audio-params",
        "current-ao",
        "audio-out-params",
        "video-bitrate",
        "audio-bitrate",
        "frame-drop-count",
        "decoder-frame-drop-count",
        "demuxer-cache-duration",
    ]
    .into_iter()
    .chain(live.into_iter().filter(|_| meters))
    .chain(["seeking"])
    .enumerate()
    {
        let request = json!({"command":["get_property", key], "request_id":id});
        write_ipc_request(&mut stream, format!("{request}\n").as_bytes(), deadline).ok()?;
        let (reply, _) = read_reply(&mut stream, deadline).ok()?;
        if reply["request_id"] != id {
            return None;
        }
        let data = &reply["data"];
        if key == "seeking" {
            if reply["error"] != "success" || data != false {
                return None;
            }
        } else if reply["error"] == "success" {
            match key {
                "time-pos" => position = data.as_f64(),
                "demuxer-cache-state" => details[key] = cache_sample(data, position),
                _ => {
                    if let Some(value) = playback_property(key, data) {
                        details[key] = value;
                    }
                }
            }
        }
    }
    (owner()? == captured).then_some(details)
}

// Only the range containing the active position can describe the current buffer.
// Keep the position, other ranges and any future cache fields inside this process.
fn cache_sample(data: &Value, position: Option<f64>) -> Value {
    let mut sample = json!({});
    for key in ["raw-input-rate", "fw-bytes"] {
        if let Some(value) = data[key].as_u64().filter(|&v| v <= (1 << 53) - 1) {
            sample[key] = json!(value);
        }
    }
    if let (Some(time), Some(ranges)) = (position, data["seekable-ranges"].as_array()) {
        for range in ranges {
            if let (Some(start), Some(end)) = (range["start"].as_f64(), range["end"].as_f64()) {
                if 0.0 <= start && start <= time && time <= end && end <= MAX_START_SECONDS {
                    sample["start"] = range["start"].clone();
                    sample["end"] = range["end"].clone();
                    break;
                }
            }
        }
    }
    sample
}

/// All text comes from an allowlist, including the few subfields we expose
/// from nested properties. Never forward an opaque object from the IPC peer.
fn playback_property(key: &str, data: &Value) -> Option<Value> {
    let fields: &[&str] = match key {
        "video-params" | "video-out-params" => &["w", "h", "gamma", "primaries"],
        "audio-params" | "audio-out-params" => {
            &["channel-count", "samplerate", "format", "channels"]
        }
        _ => &[],
    };
    if !fields.is_empty() {
        let mut result = json!({});
        for field in fields {
            if let Some(value) = playback_property(field, &data[*field]) {
                result[*field] = value;
            }
        }
        return Some(result);
    }
    let allowed = match key {
        "avsync" => return (data.as_f64()?.abs() <= 60.0).then(|| data.clone()),
        "file-format" => "matroska matroska,webm mkv webm mov,mp4,m4a,3gp,3g2,mj2 mov mp4 mpegts mpeg avi ogg flac mp3",
        "video-format" => "av1 h264 hevc h265 vp8 vp9 mpeg1video mpeg2video mpeg4 vc1 prores theora",
        "gamma" => "bt.1886 bt.709 srgb gamma2.2 gamma2.4 pq hlg st2084 smpte2084",
        "primaries" => "bt.709 bt.2020 bt.601-525 bt.601-625 display-p3 dci-p3",
        "hwdec-current" => "no videotoolbox videotoolbox-copy vaapi vaapi-copy vdpau vdpau-copy nvdec nvdec-copy cuda cuda-copy d3d11va d3d11va-copy dxva2 dxva2-copy vulkan vulkan-copy drm drm-copy",
        "current-vo" => "gpu gpu-next libmpv opengl vulkan drm x11 wayland dmabuf-wayland xv direct3d null",
        "audio-codec-name" => "aac aac_latm ac3 eac3 truehd dts flac opus mp3 mp2 vorbis alac pcm_s16le pcm_s24le pcm_s32le pcm_f32le",
        "current-ao" => "coreaudio coreaudio_exclusive avfoundation audiounit alsa pipewire pulse jack wasapi sdl openal oss null",
        "format" => "u8 u8p s16 s16p s32 s32p s64 s64p float floatp double doublep spdif-ac3 spdif-eac3 spdif-dts spdif-dts-hd spdif-truehd",
        "channels" => "mono stereo 2.1 3.0 4.0 4.1 5.0 5.0(side) 5.1 5.1(side) 6.1 7.1 7.1(wide)",
        _ => return (data.as_f64()? >= 0.0).then(|| data.clone()),
    };
    let token = data.as_str()?;
    allowed
        .split_ascii_whitespace()
        .any(|v| v == token)
        .then(|| data.clone())
}

/// The platform-tagged mpv path under `resources/` (mirrors server.rs's `node_binary_name()` and the
/// fetch script's per-platform staging). Keep these in lockstep with scripts/fetch-mpv.sh.
/// On Windows/Linux the staged artifact is a single self-contained binary; on macOS mpv is dynamically
/// linked, so the fetch script stages the whole self-contained `mpv.app` and this returns the path to
/// its inner executable (the bundle's dylibs resolve via @executable_path, so spawning it directly works).
fn mpv_binary_name() -> &'static str {
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    {
        "mpv-darwin-arm64.app/Contents/MacOS/mpv"
    }
    #[cfg(all(target_os = "macos", target_arch = "x86_64"))]
    {
        "mpv-darwin-x64.app/Contents/MacOS/mpv"
    }
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    {
        // An extracted AppImage (AppDir) staged by desktop.yml; AppRun sets up the bundled .so
        // closure and execs mpv, so it runs without a system mpv or runtime FUSE.
        "mpv-linux-x64/AppRun"
    }
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    {
        "mpv-linux-arm64/AppRun"
    }
    #[cfg(target_os = "windows")]
    {
        "mpv-win-x64.exe"
    }
}

/// Resolve the packaged runtime. A release must not silently run an unrelated PATH executable
/// when its bundle is incomplete. Only debug builds retain the explicit system-mpv convenience.
pub(crate) fn resolve_mpv_binary(resource_dir: &Path) -> Option<PathBuf> {
    let bundled = resource_dir.join(mpv_binary_name());
    if bundled.is_file() {
        return Some(bundled);
    }
    debug_system_mpv()
}

/// Debug builds only: an mpv on PATH, for local development without a staged bundle.
#[cfg(debug_assertions)]
fn debug_system_mpv() -> Option<PathBuf> {
    #[cfg(target_os = "windows")]
    let path_name = "mpv.exe";
    #[cfg(not(target_os = "windows"))]
    let path_name = "mpv";
    which_on_path(path_name).map(PathBuf::from)
}

/// Release builds never fall back to an unrelated PATH executable.
#[cfg(not(debug_assertions))]
fn debug_system_mpv() -> Option<PathBuf> {
    None
}

/// Best-effort `which`: is `name` resolvable on PATH? Used only for the dev/system-mpv fallback.
#[cfg(debug_assertions)]
fn which_on_path(name: &str) -> Option<String> {
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(name);
        if candidate.is_file() {
            return Some(candidate.to_string_lossy().into_owned());
        }
    }
    None
}

/// A fresh, process-unique IPC endpoint path for mpv's `--input-ipc-server`. On Unix this is a Unix
/// domain socket inside a mode-0700 temporary directory; on Windows it is a named pipe path
/// (`\\.\pipe\...`), which mpv expects there. A monotonic counter keeps Windows pipe names unique;
/// the Unix directory itself is already random and unique.
fn fresh_ipc_endpoint() -> Result<(PathBuf, Option<tempfile::TempDir>), String> {
    #[cfg(target_os = "windows")]
    {
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let seq = SEQ.fetch_add(1, Ordering::Relaxed);
        let unique = format!("stremiox-mpv-{}-{}", std::process::id(), seq);
        // Named pipes are not filesystem paths; build the pipe name directly.
        Ok((PathBuf::from(format!(r"\\.\pipe\{unique}")), None))
    }
    #[cfg(not(target_os = "windows"))]
    {
        let directory = tempfile::Builder::new()
            .prefix("stremiox-mpv-")
            .permissions(std::fs::Permissions::from_mode(0o700))
            .tempdir()
            .map_err(|error| format!("create private mpv IPC directory: {error}"))?;
        let mode = directory
            .path()
            .metadata()
            .map_err(|error| format!("verify mpv IPC directory: {error}"))?
            .permissions()
            .mode()
            & 0o077;
        if mode != 0 {
            return Err("mpv IPC directory is accessible outside the current user".to_owned());
        }
        // Keep the socket basename short: Unix-domain socket paths have a small platform limit, and
        // the OS temp directory can already be long (notably under macOS /var/folders).
        let socket = directory.path().join("mpv.sock");
        Ok((socket, Some(directory)))
    }
}

/// True only for the embedded server's torrent-file route at the exact authority it bound:
/// `http://127.0.0.1:<port>/<40-hex-infohash>/<decimal-index>`.
///
/// Reject every other local route, query, and authority form because the bundled server also has
/// redirecting `/yt`, `/proxy`, and root handlers. Passing one of those to native mpv would turn a
/// loopback-only gate back into a remote fetch.
fn is_loopback_torrent_url(url: &str, server_authority: &str) -> bool {
    if !server_authority.starts_with("127.0.0.1:") {
        return false;
    }
    let Ok(uri) = url.parse::<http::Uri>() else {
        return false;
    };
    if uri.scheme_str() != Some("http")
        || uri.authority().map(|authority| authority.as_str()) != Some(server_authority)
        || uri.query().is_some()
    {
        return false;
    }
    // Require the numeric host exactly. `localhost` is intentionally rejected because hosts-file
    // resolution is mutable and therefore cannot prove the request remains on loopback.
    let mut components = uri.path().split('/');
    let (Some(""), Some(info_hash), Some(file_index), None) = (
        components.next(),
        components.next(),
        components.next(),
        components.next(),
    ) else {
        return false;
    };
    info_hash.len() == 40
        && info_hash.bytes().all(|byte| byte.is_ascii_hexdigit())
        && !file_index.is_empty()
        && file_index.bytes().all(|byte| byte.is_ascii_digit())
        && file_index.parse::<u32>().is_ok()
}

/// Start mpv on `url` and load it over IPC. `resource_dir` locates the staged mpv binary; `wid` is an
/// optional native window handle to embed into (the Tauri main window's surface). When None, mpv
/// opens its own borderless window. `server_authority` is the in-process streaming server's bound
/// `127.0.0.1:<port>` (None while it is down), used to enforce the torrent gate. `start` resumes at a
/// position in seconds. Any previously running mpv is stopped first (single-player model: one playback
/// at a time, matching the single fullscreen player on Apple).
pub fn play(
    resource_dir: &Path,
    url: &str,
    wid: Option<isize>,
    server_authority: Option<&str>,
    start: Option<f64>,
    policy: sound::Policy,
) -> Result<u64, String> {
    run_lifecycle(&PLAYER_LIFECYCLE, || {
        play_locked(resource_dir, url, wid, server_authority, start, policy)
    })
}

fn play_locked(
    resource_dir: &Path,
    url: &str,
    wid: Option<isize>,
    server_authority: Option<&str>,
    start: Option<f64>,
    policy: sound::Policy,
) -> Result<u64, String> {
    // A new play request always owns the single-player slot, even when policy rejects the new URL.
    // This prevents a prior native child continuing behind a webview fallback.
    stop_locked();

    // Validate the URL is one we will play: http(s) only. Reject anything else (file://, data:, etc.)
    // so a crafted stream URL can't point mpv at the local filesystem.
    if !(url.starts_with("http://") || url.starts_with("https://")) {
        return Err("refusing to play a non-http(s) URL".to_owned());
    }
    if let Some(seconds) = start {
        if !(seconds.is_finite() && (0.0..=MAX_START_SECONDS).contains(&seconds)) {
            return Err("refusing an invalid start position".to_owned());
        }
    }

    play_native(resource_dir, url, wid, server_authority, start, policy)
}

#[cfg(target_os = "windows")]
fn play_native(
    _resource_dir: &Path,
    _url: &str,
    _wid: Option<isize>,
    _server_authority: Option<&str>,
    _start: Option<f64>,
    _policy: sound::Policy,
) -> Result<u64, String> {
    Err("secure native playback on Windows requires bounded named-pipe IPC support".to_owned())
}

#[cfg(not(target_os = "windows"))]
fn play_native(
    resource_dir: &Path,
    url: &str,
    wid: Option<isize>,
    server_authority: Option<&str>,
    start: Option<f64>,
    policy: sound::Policy,
) -> Result<u64, String> {
    let loopback =
        server_authority.is_some_and(|authority| is_loopback_torrent_url(url, authority));
    if !loopback && server_authority.is_some() {
        return Err(
            "secure native playback for remote URLs requires an attested bundled mpv runtime"
                .to_owned(),
        );
    }

    // TORRENT GATE (defensive backstop). The web client only builds a loopback URL once the shell has
    // reported the server's address; re-check here so nothing plays while the server is down.
    if !loopback {
        return Err(
            "the embedded streaming server is not listening yet; torrent stream not ready"
                .to_owned(),
        );
    }

    let mpv_bin = resolve_mpv_binary(resource_dir).ok_or_else(|| {
        format!(
            "packaged mpv runtime missing ({}). Restage the verified runtime before packaging; PATH fallback is debug-only.",
            mpv_binary_name()
        )
    })?;

    let (ipc_path, ipc_directory) = fresh_ipc_endpoint().inspect_err(|reason| {
        set_state(PlayerState::Failed {
            reason: reason.clone(),
        });
    })?;
    let supervisor = spawn_mpv(&mpv_bin, &ipc_path, wid, start, policy).map_err(|e| {
        let reason = format!("failed to launch mpv: {e}");
        set_state(PlayerState::Failed {
            reason: reason.clone(),
        });
        reason
    })?;

    let generation = NEXT_PLAYER_GENERATION.fetch_add(1, Ordering::SeqCst);
    let supervisor = Arc::new(Mutex::new(Some(supervisor)));
    let replaced = replace_player_recovering_poison(
        &PLAYER,
        Player {
            supervisor: Arc::clone(&supervisor),
            generation,
            embedded: wid.is_some(),
            seek_revision: 0,
            seeks_pending: 0,
            replay: Arc::new(replay::State::with_sound(policy)),
            ipc_path: ipc_path.clone(),
            _ipc_directory: ipc_directory,
        },
    );
    if let Some(player) = replaced {
        // Concurrent play commands should be serialized by the frontend, but fail closed if a
        // second child was nevertheless still parked. Dropping Child alone does not terminate it.
        terminate_player(player);
    }

    let start_result = supervisor
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .as_mut()
        .expect("player supervisor was parked before start")
        .start();
    if let Err(error) = start_result {
        stop_locked();
        let reason = format!("failed to start supervised mpv: {error}");
        set_state(PlayerState::Failed {
            reason: reason.clone(),
        });
        return Err(reason);
    }

    // Wait for the IPC socket, then loadfile. If the socket never appears, mpv almost certainly died
    // on startup (bad flag, missing GPU); surface that as Failed and clean up.
    if let Err(e) = wait_for_ipc(&ipc_path) {
        stop_locked();
        let reason = format!("mpv IPC did not come up: {e}");
        set_state(PlayerState::Failed {
            reason: reason.clone(),
        });
        return Err(reason);
    }

    // `loadfile <url> replace` starts playback immediately (mpv was launched paused-less). Quoting is
    // handled by JSON encoding of the command array, so a URL with odd characters is safe.
    let load = json!({ "command": ["loadfile", url, "replace"] });
    let (_, stream, events) = send_and_observe(&ipc_path, &load).map_err(|e| {
        stop_locked();
        let reason = format!("failed to load the stream in mpv: {e}");
        set_state(PlayerState::Failed {
            reason: reason.clone(),
        });
        reason
    })?;

    set_state(PlayerState::Playing);
    if let Err(reason) = spawn_player_monitor(generation, supervisor, Some((stream, events))) {
        stop_locked();
        set_state(PlayerState::Failed {
            reason: reason.clone(),
        });
        return Err(reason);
    }
    Ok(generation)
}

/// Spawn the parked mpv supervisor with the DV-aware, loopback-friendly target arguments. The
/// target itself does not start until `play_native` stores the supervisor and sends its GO byte.
///
/// Flag rationale:
/// - `--input-ipc-server=<path>`  : the JSON IPC endpoint we drive transport through.
/// - `--vo=gpu-next` + `--gpu-api=auto` : libplacebo video output, the path that does DV-aware HDR
///   tonemapping (see the HONEST DV NOTE at the top). gpu-next is the modern default; auto picks the
///   best backend per OS (d3d11/vulkan/opengl).
/// - `--hwdec=auto-safe`          : hardware decode (HEVC/AV1) where the driver is known-good, which
///   is the whole reason for mpv over the webview on Windows.
/// - `--tone-mapping=bt.2390`     : a sane HDR->SDR tone curve for non-HDR displays.
/// - `--force-window=immediate` + `--keep-open=no` : show the window right away; exit playback (but
///   not the process, IPC stays up) at end of file.
/// - `--no-terminal` / `--really-quiet` : we own lifecycle via IPC, not a TTY.
/// - trust-policy flags disable late config/script/watch-later overrides, require peer verification
///   at mpv and FFmpeg levels, and propagate the FFmpeg option to adaptive child requests.
/// - `--wid=<handle>`             : embed into the host window surface when one was provided.
fn spawn_mpv(
    mpv_bin: &Path,
    ipc_path: &Path,
    wid: Option<isize>,
    start: Option<f64>,
    policy: sound::Policy,
) -> std::io::Result<SupervisedChild> {
    let mut args = mpv_args(ipc_path, wid, start);
    args.extend(policy.args());
    let mut cmd = SupervisedChild::command(mpv_bin, &args)?;
    cmd.stdout(Stdio::null()).stderr(Stdio::null());

    SupervisedChild::spawn(cmd)
}

fn mpv_args(ipc_path: &Path, wid: Option<isize>, start: Option<f64>) -> Vec<String> {
    let mut args = vec![
        format!("--input-ipc-server={}", ipc_path.to_string_lossy()),
        "--vo=gpu-next".to_owned(),
        "--gpu-api=auto".to_owned(),
        "--hwdec=auto-safe".to_owned(),
        "--tone-mapping=bt.2390".to_owned(),
        "--force-window=immediate".to_owned(),
        "--keep-open=no".to_owned(),
        "--idle=once".to_owned(),
        "--no-terminal".to_owned(),
        "--really-quiet".to_owned(),
    ];
    args.extend(REQUIRED_MPV_SECURITY_ARGS.map(str::to_owned));

    if let Some(handle) = wid {
        // mpv reads --wid as the native parent (X11 Window / HWND / NSView pointer). Embedding keeps
        // playback inside the app window; without it mpv opens its own borderless window, which is a
        // fine fallback on platforms where embedding is unreliable.
        args.push(format!("--wid={handle}"));
    }
    if let Some(seconds) = start.filter(|seconds| *seconds > 0.0) {
        // Validated finite and bounded in play_locked; a plain decimal cannot carry another option.
        args.push(format!("--start={seconds:.3}"));
    }
    args
}

/// Block until mpv's IPC endpoint is connectable, or the connect timeout elapses. Uses the same
/// transport (unix socket / windows named pipe) the command path uses, so "connectable" means "ready
/// to take commands".
fn wait_for_ipc(ipc_path: &Path) -> Result<(), String> {
    let deadline = Instant::now() + IPC_CONNECT_TIMEOUT;
    loop {
        if try_connect(ipc_path).is_ok() {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err("timed out waiting for the mpv IPC socket".to_owned());
        }
        std::thread::sleep(IPC_CONNECT_POLL);
    }
}

/// Pause or resume the active player through a fixed command shape.
pub fn set_paused(paused: bool) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let _ = paused;
        Err("native player transport is disabled on Windows".to_owned())
    }
    #[cfg(not(target_os = "windows"))]
    {
        replay::set_paused(paused)
    }
}

/// Seek relative to the current position. Reject non-finite and implausibly large offsets before
/// IPC so the public boundary cannot be repurposed as a generic command channel.
pub fn seek_relative(seconds: f64) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let _ = seconds;
        Err("native player transport is disabled on Windows".to_owned())
    }
    #[cfg(not(target_os = "windows"))]
    {
        const MAX_RELATIVE_SEEK_SECONDS: f64 = 24.0 * 60.0 * 60.0;
        if !seconds.is_finite() || seconds.abs() > MAX_RELATIVE_SEEK_SECONDS {
            return Err("relative seek must be finite and within 24 hours".to_owned());
        }
        replay::seek_relative(seconds)
    }
}

/// Stop and reap the supervised mpv target, then reset state. Idempotent. Tries a graceful `quit`
/// over IPC first, then closes the supervisor ownership pipe, which force-kills and waits mpv.
pub fn stop() {
    run_lifecycle(&PLAYER_LIFECYCLE, stop_locked);
}

fn stop_locked() {
    // Revoke controls before the last progress read, which can block on a slow peer.
    if let Some(player) = PLAYER.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
        player.replay.revoke();
    }
    // Capture the exact position before tearing mpv down, so quitting (or switching titles) records an
    // accurate resume point. Done while PLAYER still holds the running child, so the IPC read succeeds.
    #[cfg(not(target_os = "windows"))]
    report_position_now();

    let player = PLAYER
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .take();

    if let Some(player) = player {
        terminate_player(player);
    }

    set_state(PlayerState::Idle {
        reason: "stopped".to_owned(),
        session_id: None,
    });
}

/// Park a new supervised child even after a prior panic poisoned the mutex. Silently skipping this
/// store would lose the only ownership-pipe writer and helper reap handle.
fn replace_player_recovering_poison(
    slot: &Mutex<Option<Player>>,
    player: Player,
) -> Option<Player> {
    slot.lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .replace(player)
}

/// Ask mpv to quit, then close the ownership pipe and wait until the helper has killed and reaped it.
fn terminate_player(player: Player) {
    #[cfg(not(target_os = "windows"))]
    let _ = send_ipc(&player.ipc_path, &json!({ "command": ["quit"] }));
    let supervisor = player
        .supervisor
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .take();
    if let Some(supervisor) = supervisor {
        supervisor.shutdown_and_wait();
    }
    // Best-effort: drop the stale Unix socket file (named pipes vanish with the process).
    #[cfg(not(target_os = "windows"))]
    {
        let _ = std::fs::remove_file(&player.ipc_path);
    }
}

/// Poll the parked supervisor so an mpv crash cannot leave `Playing` stale. The generation check
/// makes the exit notification ownership-specific: an old monitor can never clear or relabel a
/// newer play that has already replaced its slot.
fn spawn_player_monitor(
    generation: u64,
    supervisor: Arc<Mutex<Option<SupervisedChild>>>,
    mut playback: Option<(IpcStream, PlaybackEvents)>,
) -> Result<(), String> {
    std::thread::Builder::new()
        .name("vortx-mpv-monitor".to_owned())
        .spawn(move || loop {
            let exit = {
                let mut slot = supervisor
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
                match slot.as_mut() {
                    Some(child) => match child.try_wait() {
                        Ok(Some(status)) => {
                            slot.take();
                            Some((
                                status.success(),
                                format!("mpv supervisor exited ({status})"),
                            ))
                        }
                        Ok(None) => None,
                        Err(error) => {
                            if let Some(child) = slot.take() {
                                child.shutdown_and_wait();
                            }
                            Some((false, format!("mpv supervisor wait failed: {error}")))
                        }
                    },
                    None => return,
                }
            };
            if let Some((stream, events)) = playback.as_mut() {
                events.poll(stream);
                replay::observe(generation, events);
            }
            if let Some((clean, reason)) = exit {
                let state = if clean && playback.is_some_and(|(_, events)| events.natural_end()) {
                    PlayerState::Idle {
                        reason: "eof".to_owned(),
                        session_id: Some(generation.to_string()),
                    }
                } else {
                    PlayerState::Failed { reason }
                };
                handle_player_exit(generation, &supervisor, state);
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        })
        .map(|_| ())
        .map_err(|error| format!("failed to start mpv crash monitor: {error}"))
}

fn handle_player_exit(
    generation: u64,
    supervisor: &Arc<Mutex<Option<SupervisedChild>>>,
    state: PlayerState,
) {
    run_lifecycle(&PLAYER_LIFECYCLE, || {
        let removed = {
            let mut slot = PLAYER
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if slot.as_ref().is_some_and(|player| {
                player.generation == generation && Arc::ptr_eq(&player.supervisor, supervisor)
            }) {
                slot.take()
            } else {
                None
            }
        };
        if removed.is_some() {
            set_state(state);
        }
    });
}

fn run_lifecycle<T>(lock: &Mutex<()>, operation: impl FnOnce() -> T) -> T {
    let _guard = lock.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    operation()
}

// ---- IPC transport (platform-specific) ---------------------------------------------------------
//
// mpv's JSON IPC uses a unix domain socket on macOS/Linux and a named pipe on Windows. The std lib
// has no cross-platform abstraction for these, so each platform has a small connect helper; the
// request/response framing (one JSON line out, one line back) is shared.

/// mpv sends these events over the same connection as loadfile, sometimes in the
/// same read as the reply. Only one unambiguous file is eligible for automatic Next.
#[derive(Debug, Default, PartialEq)]
enum FilePhase {
    #[default]
    Waiting,
    Loading(u64),
    Loaded(u64),
    Ended(u64),
    Invalid,
}

#[derive(Debug, Default)]
struct PlaybackEvents {
    pending: Vec<u8>,
    phase: FilePhase,
    expected: Option<u64>,
    closed: bool,
    restarted: bool,
    scene_position: Option<f64>,
    scene_seek: bool,
    scene_muted: bool,
    scene_unmuted: bool,
}

impl PlaybackEvents {
    fn event(&mut self, message: &Value) {
        use FilePhase::*;
        let id = message.get("playlist_entry_id").and_then(Value::as_u64);
        self.phase = match (message.get("event").and_then(Value::as_str), &self.phase) {
            (Some("seek"), _) => {
                // A position queued earlier in this same poll belongs to the old visit.
                self.scene_position = None;
                self.scene_seek = true;
                return;
            }
            (Some("property-change"), _) => {
                match message["name"].as_str() {
                    Some("time-pos") => self.scene_position = message["data"].as_f64(),
                    Some("mute") if message["data"] == true => self.scene_muted = true,
                    Some("mute") if self.scene_muted && message["data"] == false => {
                        self.scene_unmuted = true;
                    }
                    _ => (),
                }
                return;
            }
            (Some("playback-restart"), _) => {
                self.restarted = true;
                return;
            }
            (Some("start-file"), Waiting) => id.filter(|&id| id > 0).map_or(Invalid, Loading),
            (Some("file-loaded"), Loading(id)) => Loaded(*id),
            (Some("end-file"), Loaded(active))
                if Some(*active) == id
                    && message["reason"] == "eof"
                    && message.get("file_error").is_none()
                    && message.get("playlist_insert_id").is_none() =>
            {
                Ended(*active)
            }
            (Some("start-file" | "file-loaded" | "end-file" | "queue-overflow"), _) | (None, _) => {
                Invalid
            }
            _ => return,
        };
    }

    /// Retain incomplete lines between reads. A broken or oversized event makes
    /// completion uncertain, but never prevents an ordinary command reply.
    fn receive(&mut self, bytes: &[u8], reply: &mut Option<Value>) {
        for part in bytes.split_inclusive(|b| *b == b'\n') {
            if self.pending.len() + part.len() > IPC_RESPONSE_LIMIT {
                self.phase = FilePhase::Invalid;
                self.pending.clear();
                return;
            }
            self.pending.extend_from_slice(part);
            if !part.ends_with(b"\n") {
                continue;
            }
            let parsed = serde_json::from_slice::<Value>(&self.pending);
            self.pending.clear();
            match parsed {
                Ok(message) if message.get("event").is_some() => self.event(&message),
                Ok(message) if reply.is_none() => *reply = Some(message),
                _ => self.phase = FilePhase::Invalid,
            }
        }
    }

    /// Called on the existing supervisor tick. The socket is nonblocking, and
    /// each tick has a fixed read budget even if a peer keeps writing.
    fn poll(&mut self, stream: &mut IpcStream) {
        if self.closed || self.phase == FilePhase::Invalid {
            return;
        }
        let mut chunk = [0; 4096];
        for _ in 0..IPC_RESPONSE_LIMIT / chunk.len() {
            match stream.read(&mut chunk) {
                Ok(0) => {
                    self.closed = true;
                    return;
                }
                Ok(n) => {
                    let mut unexpected = None;
                    self.receive(&chunk[..n], &mut unexpected);
                    if unexpected.is_some() {
                        self.phase = FilePhase::Invalid;
                        return;
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => return,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    self.phase = FilePhase::Invalid;
                    return;
                }
            }
        }
    }

    fn natural_end(&self) -> bool {
        self.closed
            && self.pending.is_empty()
            && matches!(self.phase, FilePhase::Ended(id) if self.expected.is_none_or(|expected| id == expected))
    }
}

fn send_ipc(ipc_path: &Path, value: &Value) -> Result<Value, String> {
    send_and_observe(ipc_path, value).map(|(reply, _, _)| reply)
}

fn send_and_observe(
    ipc_path: &Path,
    value: &Value,
) -> Result<(Value, IpcStream, PlaybackEvents), String> {
    send_and_observe_until(ipc_path, value, Instant::now() + IPC_IO_TIMEOUT)
}

fn send_and_observe_until(
    ipc_path: &Path,
    value: &Value,
    deadline: Instant,
) -> Result<(Value, IpcStream, PlaybackEvents), String> {
    let mut stream = try_connect(ipc_path)?;
    configure_ipc_deadline_mode(&stream)?;
    let mut line = serde_json::to_string(value).map_err(|e| format!("encode command: {e}"))?;
    line.push('\n');
    write_ipc_request(&mut stream, line.as_bytes(), deadline)?;
    let (reply, mut events) = read_reply(&mut stream, deadline)?;
    if let Some(id) = reply["data"].get("playlist_entry_id") {
        match id.as_u64() {
            Some(n) if n > 0 => events.expected = Some(n),
            _ => events.phase = FilePhase::Invalid,
        }
    }
    match reply.get("error").and_then(Value::as_str) {
        Some("success") => Ok((reply, stream, events)),
        Some(error) => Err(format!("mpv IPC command failed: {error}")),
        None => Err("mpv IPC reply did not contain a result".to_owned()),
    }
}

/// Read newline-delimited JSON replies until we get one that is NOT an async event (mpv interleaves
/// `{"event":...}` notifications with command replies). Returns the first non-event JSON object.
fn read_reply(
    stream: &mut IpcStream,
    deadline: Instant,
) -> Result<(Value, PlaybackEvents), String> {
    configure_ipc_deadline_mode(stream)?;
    let mut events = PlaybackEvents::default();
    let mut received = 0usize;
    loop {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .filter(|duration| !duration.is_zero())
            .ok_or_else(|| "mpv IPC response exceeded its wall deadline".to_owned())?;

        let mut chunk = [0u8; 1024];
        match stream.read(&mut chunk) {
            Ok(0) => return Err("mpv IPC closed before replying".to_owned()),
            Ok(read) => {
                received = received.saturating_add(read);
                if received > IPC_RESPONSE_LIMIT {
                    return Err("mpv IPC response exceeded its size limit".to_owned());
                }
                let mut reply = None;
                events.receive(&chunk[..read], &mut reply);
                if let Some(reply) = reply {
                    return Ok((reply, events));
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(remaining.min(Duration::from_millis(5)));
            }
            Err(error) if error.kind() == std::io::ErrorKind::TimedOut => continue,
            Err(error) => return Err(format!("read IPC reply: {error}")),
        }
    }
}

#[cfg(not(target_os = "windows"))]
fn configure_ipc_deadline_mode(stream: &IpcStream) -> Result<(), String> {
    stream
        .set_nonblocking(true)
        .map_err(|error| format!("set IPC nonblocking mode: {error}"))
}

#[cfg(target_os = "windows")]
fn configure_ipc_deadline_mode(_stream: &IpcStream) -> Result<(), String> {
    Err("native player transport is disabled on Windows".to_owned())
}

fn write_ipc_request(
    stream: &mut IpcStream,
    request: &[u8],
    deadline: Instant,
) -> Result<(), String> {
    let mut written = 0usize;
    while written < request.len() {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .filter(|duration| !duration.is_zero())
            .ok_or_else(|| "mpv IPC request exceeded its wall deadline".to_owned())?;
        match stream.write(&request[written..]) {
            Ok(0) => return Err("mpv IPC closed while writing the command".to_owned()),
            Ok(count) => written += count,
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(remaining.min(Duration::from_millis(5)));
            }
            Err(error) => return Err(format!("write IPC command: {error}")),
        }
    }
    stream
        .flush()
        .map_err(|error| format!("flush IPC command: {error}"))
}

/// A connected IPC stream: a UnixStream on Unix, a File over the named pipe on Windows. Both
/// implement Read + Write, which is all the framing code needs.
#[cfg(not(target_os = "windows"))]
type IpcStream = std::os::unix::net::UnixStream;
#[cfg(target_os = "windows")]
type IpcStream = std::fs::File;

/// Connect to mpv's IPC endpoint. `send_ipc` switches it to nonblocking mode and enforces one wall
/// deadline across request and response, so trickled reads cannot reset a per-syscall timer.
#[cfg(not(target_os = "windows"))]
fn try_connect(ipc_path: &Path) -> Result<IpcStream, String> {
    std::os::unix::net::UnixStream::connect(ipc_path)
        .map_err(|error| format!("connect mpv IPC socket: {error}"))
}

/// Windows: mpv exposes the IPC as a named pipe, which is opened like a file. We open it read+write.
/// Named pipes don't support std's socket timeouts, but mpv answers commands promptly; the connect
/// itself failing (pipe not yet created) is what the wait_for_ipc poll loop handles.
#[cfg(target_os = "windows")]
fn try_connect(ipc_path: &Path) -> Result<IpcStream, String> {
    std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(ipc_path)
        .map_err(|e| format!("open mpv IPC pipe: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEST_AUTHORITY: &str = "127.0.0.1:11470";
    const HASH: &str = "0123456789abcdef0123456789abcdef01234567";

    #[test]
    fn torrent_gate_follows_the_bound_server_authority() {
        let url = format!("http://127.0.0.1:52311/{HASH}/0");
        assert!(is_loopback_torrent_url(&url, "127.0.0.1:52311"));
        assert!(!is_loopback_torrent_url(&url, TEST_AUTHORITY));
        assert!(!is_loopback_torrent_url(
            &format!("http://0.0.0.0:52311/{HASH}/0"),
            "0.0.0.0:52311"
        ));
    }

    #[test]
    fn start_position_is_bounded_and_passed_as_a_plain_decimal() {
        let socket = Path::new("/tmp/vortx-test.sock");
        assert!(mpv_args(socket, None, Some(90.5)).contains(&"--start=90.500".to_owned()));
        assert!(!mpv_args(socket, None, None)
            .iter()
            .any(|arg| arg.starts_with("--start")));
        assert!(!mpv_args(socket, None, Some(0.0))
            .iter()
            .any(|arg| arg.starts_with("--start")));
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let url = format!("http://127.0.0.1:11470/{HASH}/0");
        for bad in [f64::NAN, f64::INFINITY, -1.0, MAX_START_SECONDS + 1.0] {
            let error = play(
                &std::env::temp_dir(),
                &url,
                None,
                Some(TEST_AUTHORITY),
                Some(bad),
                sound::Policy::default(),
            )
            .unwrap_err();
            assert!(error.contains("invalid start"), "got: {error}");
        }
    }
    use std::process::Command;
    use std::sync::mpsc;

    pub(super) static TEST_GUARD: Mutex<()> = Mutex::new(());

    #[cfg(unix)]
    #[test]
    fn playback_info_is_session_bound_and_never_returns_private_properties() {
        use std::io::{BufRead, BufReader};
        use std::os::unix::net::UnixListener;

        let _guard = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("details");
        let listener = UnixListener::bind(&path).unwrap();
        let player = Player {
            supervisor: Arc::new(Mutex::new(None)),
            generation: 123,
            embedded: false,
            seek_revision: 0,
            seeks_pending: 0,
            replay: Arc::default(),
            ipc_path: path,
            _ipc_directory: Some(directory),
        };
        assert!(PLAYER.lock().unwrap().replace(player).is_none());
        assert!(details_for("122", true).is_none());
        let server = std::thread::spawn(move || {
            for (metering, replace) in [(false, false), (true, false), (true, true)] {
                let (mut socket, _) = listener.accept().unwrap();
                socket.set_read_timeout(Some(IPC_IO_TIMEOUT)).unwrap();
                let mut input = BufReader::new(socket.try_clone().unwrap());
                loop {
                    let mut line = String::new();
                    if input.read_line(&mut line).unwrap() == 0 {
                        break;
                    }
                    let request: Value = serde_json::from_str(&line).unwrap();
                    assert_eq!(request["command"][0], "get_property");
                    let value = match request["command"][1].as_str().unwrap() {
                        "video-params" => {
                            json!({"w":1920, "h":1080, "gamma":"pq", "path":"private"})
                        }
                        "audio-out-params" => {
                            json!({"channel-count":2, "samplerate":48000, "format":"float", "device":"private"})
                        }
                        "video-format" => json!("hevc"),
                        "current-ao" => json!("coreaudio"),
                        "audio-bitrate" => json!(-1),
                        "frame-drop-count" => json!(0),
                        "demuxer-cache-state" => {
                            assert!(metering);
                            json!({"fw-bytes":1200000,"raw-input-rate":1250000,"path":"private",
                                "seekable-ranges":[{"start":2,"end":5}, {"start":40,"end":30},
                                {"start":10,"end":48.5,"title":"private"}]})
                        }
                        "time-pos" => json!(25.0),
                        "avsync" => json!(-0.012),
                        "vo-delayed-frame-count" => json!(2),
                        "mistimed-frame-count" => json!(3),
                        "estimated-vf-fps" => json!(24.0),
                        "seeking" => json!(false),
                        "audio-device" | "path" | "filename" | "metadata" => {
                            panic!("private property")
                        }
                        _ => json!("https://private.invalid"),
                    };
                    if replace {
                        PLAYER.lock().unwrap().as_mut().unwrap().seek_revision += 1;
                    }
                    writeln!(
                        socket,
                        "{}",
                        json!({"error":"success", "data":value, "request_id":request["request_id"]})
                    )
                    .unwrap();
                }
            }
        });
        let basic = details_for("123", false).unwrap();
        assert!(basic.get("avsync").is_none());
        assert!(basic.get("demuxer-cache-state").is_none());
        let details = details_for("123", true).unwrap();
        assert_eq!(
            details["demuxer-cache-state"],
            json!({"fw-bytes":1200000,"raw-input-rate":1250000,"start":10,"end":48.5})
        );
        assert!(details.get("time-pos").is_none());
        assert_eq!(details["avsync"], -0.012);
        assert_eq!(details["vo-delayed-frame-count"], 2);
        assert_eq!(details["mistimed-frame-count"], 3);
        assert_eq!(details["estimated-vf-fps"], 24.0);
        assert_eq!(details["video-params"]["w"], 1920);
        assert_eq!(details["audio-out-params"]["format"], "float");
        assert_eq!(details["frame-drop-count"], 0);
        assert_eq!(details["current-ao"], "coreaudio");
        assert_eq!(details["video-format"], "hevc");
        assert!(details.get("audio-bitrate").is_none());
        assert!(!details.to_string().contains("private"));
        assert!(
            details_for("123", true).is_none(),
            "a seek invalidated the sample"
        );
        server.join().unwrap();
        PLAYER.lock().unwrap().take();
    }

    fn spawn_dummy_player(generation: u64) -> (Player, u32) {
        #[cfg(not(target_os = "windows"))]
        let child = Command::new("sleep")
            .arg("30")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn dummy player");
        #[cfg(target_os = "windows")]
        let child = Command::new("cmd")
            .args(["/C", "ping", "-n", "30", "127.0.0.1"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn dummy player");
        let pid = child.id();
        let ipc_directory = tempfile::tempdir().expect("dummy IPC directory");
        (
            Player {
                supervisor: Arc::new(Mutex::new(Some(SupervisedChild::unsupervised(child)))),
                generation,
                embedded: false,
                seek_revision: 0,
                seeks_pending: 0,
                replay: Arc::default(),
                ipc_path: ipc_directory.path().join("mpv.sock"),
                _ipc_directory: Some(ipc_directory),
            },
            pid,
        )
    }

    fn pid_is_alive(pid: u32) -> bool {
        #[cfg(not(target_os = "windows"))]
        {
            Command::new("kill")
                .args(["-0", &pid.to_string()])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .map(|status| status.success())
                .unwrap_or(false)
        }
        #[cfg(target_os = "windows")]
        {
            Command::new("tasklist")
                .args(["/FI", &format!("PID eq {pid}"), "/NH"])
                .output()
                .map(|output| String::from_utf8_lossy(&output.stdout).contains(&pid.to_string()))
                .unwrap_or(false)
        }
    }

    #[test]
    fn status_defaults_to_idle_before_play() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        stop();
        match status() {
            PlayerState::Idle { .. } => {}
            other => panic!("expected Idle before play, got {other:?}"),
        }
    }

    #[test]
    fn exact_loopback_torrent_urls_are_recognized() {
        assert!(is_loopback_torrent_url(
            "http://127.0.0.1:11470/0123456789abcdef0123456789abcdef01234567/0",
            TEST_AUTHORITY
        ));
        assert!(is_loopback_torrent_url(
            "http://127.0.0.1:11470/ABCDEF0123456789ABCDEF0123456789ABCDEF01/4294967295",
            TEST_AUTHORITY
        ));
        assert!(!is_loopback_torrent_url(
            "https://cdn.example.com/movie.mkv",
            TEST_AUTHORITY
        ));
        assert!(!is_loopback_torrent_url(
            "http://127.0.0.1:8080/other",
            TEST_AUTHORITY
        ));
        assert!(!is_loopback_torrent_url(
            "http://localhost:11470/0123456789abcdef0123456789abcdef01234567/0",
            TEST_AUTHORITY
        ));
        assert!(!is_loopback_torrent_url(
            "http://evil.example/?next=http://127.0.0.1:11470/abc/1",
            TEST_AUTHORITY
        ));
        assert!(!is_loopback_torrent_url(
            "http://127.0.0.1.evil.example:11470/abc/1",
            TEST_AUTHORITY
        ));
        for rejected in [
            "https://127.0.0.1:11470/0123456789abcdef0123456789abcdef01234567/0",
            "http://127.0.0.1:11470/yt/video",
            "http://127.0.0.1:11470/proxy/0",
            "http://127.0.0.1:11470/0123456789abcdef0123456789abcdef01234567/create",
            "http://127.0.0.1:11470/0123456789abcdef0123456789abcdef01234567/0?redirect=1",
            "http://user@127.0.0.1:11470/0123456789abcdef0123456789abcdef01234567/0",
            "http://127.0.0.1:011470/0123456789abcdef0123456789abcdef01234567/0",
            "http://127.0.0.1:11470/0123456789abcdef0123456789abcdef01234567/4294967296",
        ] {
            assert!(
                !is_loopback_torrent_url(rejected, TEST_AUTHORITY),
                "unexpectedly accepted: {rejected}"
            );
        }
    }

    #[test]
    fn play_rejects_non_http_urls() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let dir = std::env::temp_dir();
        for bad in [
            "file:///etc/passwd",
            "data:text/plain,hi",
            "ftp://example.com/x",
            "javascript:alert(1)",
        ] {
            let err = play(
                &dir,
                bad,
                None,
                Some(TEST_AUTHORITY),
                None,
                sound::Policy::default(),
            )
            .unwrap_err();
            assert!(
                err.contains("non-http(s)"),
                "expected non-http rejection for {bad}, got: {err}"
            );
        }
    }

    #[test]
    #[cfg(not(target_os = "windows"))]
    fn remote_native_playback_requires_an_attested_bundle() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let err = play(
            &std::env::temp_dir(),
            "https://cdn.example.com/movie.mkv",
            None,
            Some(TEST_AUTHORITY),
            None,
            sound::Policy::default(),
        )
        .unwrap_err();
        assert!(err.contains("attested bundled mpv runtime"), "got: {err}");
    }

    #[test]
    #[cfg(not(target_os = "windows"))]
    fn play_enforces_the_torrent_gate_for_loopback_urls() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let dir = std::env::temp_dir();
        // server NOT listening -> a loopback (torrent) URL must be refused before any spawn.
        let err = play(
            &dir,
            "http://127.0.0.1:11470/deadbeefdeadbeefdeadbeefdeadbeefdeadbeef/0",
            None,
            None,
            None,
            sound::Policy::default(),
        )
        .unwrap_err();
        assert!(
            err.contains("not listening"),
            "expected torrent-gate rejection, got: {err}"
        );
    }

    #[test]
    fn mpv_binary_name_matches_the_host_target() {
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        let expected = "mpv-darwin-arm64.app/Contents/MacOS/mpv";
        #[cfg(all(target_os = "macos", target_arch = "x86_64"))]
        let expected = "mpv-darwin-x64.app/Contents/MacOS/mpv";
        #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
        let expected = "mpv-linux-x64/AppRun";
        #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
        let expected = "mpv-linux-arm64/AppRun";
        #[cfg(target_os = "windows")]
        let expected = "mpv-win-x64.exe";

        assert_eq!(mpv_binary_name(), expected);
    }

    #[test]
    fn fresh_ipc_path_is_unique_and_platform_shaped() {
        let (a, a_directory) = fresh_ipc_endpoint().expect("first private IPC path");
        let (b, b_directory) = fresh_ipc_endpoint().expect("second private IPC path");
        assert_ne!(a, b, "consecutive IPC paths must differ");
        #[cfg(target_os = "windows")]
        assert!(a.to_string_lossy().starts_with(r"\\.\pipe\"));
        #[cfg(not(target_os = "windows"))]
        {
            assert!(a.to_string_lossy().ends_with(".sock"));
            let directory = a.parent().expect("IPC directory");
            assert_eq!(
                std::fs::metadata(directory)
                    .expect("private IPC directory metadata")
                    .permissions()
                    .mode()
                    & 0o077,
                0
            );
        }
        drop(a_directory);
        drop(b_directory);
    }

    #[test]
    fn spawned_mpv_args_fail_closed_on_media_tls() {
        let args = mpv_args(Path::new("/tmp/vortx-test.sock"), Some(42), None);
        let expected_security = [
            "--no-config",
            "--load-scripts=no",
            "--no-ytdl",
            "--resume-playback=no",
            "--tls-verify=yes",
            "--stream-lavf-o=tls_verify=1,reconnect=1,reconnect_streamed=1,reconnect_delay_max=7",
            "--demuxer-lavf-o=tls_verify=1",
            "--demuxer-lavf-propagate-opts=yes",
        ];
        let security_start = args
            .iter()
            .position(|argument| argument == expected_security[0])
            .expect("security policy starts after ordinary args");
        assert_eq!(
            args[security_start..security_start + expected_security.len()]
                .iter()
                .map(String::as_str)
                .collect::<Vec<_>>(),
            expected_security
        );
        assert_eq!(
            args.iter()
                .filter(|argument| argument.starts_with("--tls-verify="))
                .count(),
            1
        );
        assert!(!args.iter().any(|argument| {
            argument == "--ytdl"
                || argument.starts_with("--ytdl=")
                || argument.starts_with("--no-ytdl=")
        }));
        assert!(args.iter().any(|argument| argument == "--idle=once"));
        assert!(args.iter().any(|argument| argument == "--wid=42"));
    }

    #[test]
    #[cfg(not(target_os = "windows"))]
    fn ipc_reply_skips_events_within_one_bounded_exchange() {
        let (mut reader, mut writer) =
            std::os::unix::net::UnixStream::pair().expect("IPC socket pair");
        writer
            .write_all(b"{\"event\":\"property-change\"}\n{\"error\":\"success\",\"data\":42}\n")
            .expect("write IPC replies");
        drop(writer);
        let (reply, _) = read_reply(&mut reader, Instant::now() + Duration::from_secs(1))
            .expect("bounded IPC reply");
        assert_eq!(reply.get("data").and_then(Value::as_i64), Some(42));
    }

    #[test]
    fn native_end_needs_one_loaded_file_and_an_intact_final_line() {
        let start = json!({"event":"start-file", "playlist_entry_id":17});
        let loaded = json!({"event":"file-loaded"});
        let end = json!({"event":"end-file", "playlist_entry_id":17, "reason":"eof"});
        let mut events = PlaybackEvents::default();
        events.event(&start);
        events.event(&loaded);
        events.event(&end);
        assert!(!events.natural_end());
        events.closed = true;
        assert!(events.natural_end());
        events.expected = Some(15);
        assert!(!events.natural_end());
        events.expected = Some(17);
        events.receive(b"{", &mut None);
        assert!(!events.natural_end());

        let mut broken = end.clone();
        broken["file_error"] = json!("decode");
        let lost = json!({"event":"queue-overflow"});
        for sequence in [
            vec![&end],
            vec![&start, &end],
            vec![&start, &start, &loaded, &end],
            vec![&start, &loaded, &broken],
            vec![&start, &loaded, &lost, &end],
            vec![&start, &loaded, &end, &start],
            vec![&start, &loaded, &end, &end],
        ] {
            let mut events = PlaybackEvents::default();
            for message in sequence {
                events.event(message);
            }
            events.closed = true;
            assert!(!events.natural_end());
        }
        for reason in ["stop", "error", "quit", "redirect", "unknown"] {
            let mut events = PlaybackEvents::default();
            events.event(&start);
            events.event(&loaded);
            events.event(&json!({"event":"end-file", "playlist_entry_id":17, "reason":reason}));
            events.closed = true;
            assert!(!events.natural_end());
        }
    }

    #[test]
    #[cfg(not(target_os = "windows"))]
    fn native_events_survive_interleaved_reply_and_partial_reads() {
        for (before, after) in [(true, false), (false, true), (false, false)] {
            let (mut reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
            let start = b"{\"event\":\"start-file\",\"playlist_entry_id\":2}\n";
            if before {
                writer.write_all(start).unwrap();
            }
            writer.write_all(b"{\"error\":\"success\"}\n").unwrap();
            if after {
                writer.write_all(&start[..8]).unwrap();
            }
            let (reply, mut events) =
                read_reply(&mut reader, Instant::now() + Duration::from_secs(1)).unwrap();
            assert_eq!(reply["error"], "success");
            if !before {
                writer
                    .write_all(if after { &start[8..] } else { start })
                    .unwrap();
            }
            writer.write_all(b"{\"event\":\"file-loaded\"}\n{\"event\":\"end-file\",\"playlist_entry_id\":2,\"reason\":\"eof\"}\n").unwrap();
            drop(writer);
            events.poll(&mut reader);
            assert!(events.natural_end());
        }
    }

    #[test]
    fn native_events_reject_oversized_or_damaged_input() {
        for bad in [
            vec![b'x'; IPC_RESPONSE_LIMIT + 1],
            b"not an event\n".to_vec(),
        ] {
            let mut events = PlaybackEvents::default();
            events.receive(&bad, &mut None);
            assert_eq!(events.phase, FilePhase::Invalid);
            assert!(events.pending.len() <= IPC_RESPONSE_LIMIT);
        }
    }

    #[test]
    #[cfg(not(target_os = "windows"))]
    fn ipc_reply_rejects_an_oversized_peer_response() {
        let (mut reader, mut writer) =
            std::os::unix::net::UnixStream::pair().expect("IPC socket pair");
        let sender = std::thread::spawn(move || {
            let oversized = vec![b'x'; IPC_RESPONSE_LIMIT + 1];
            let _ = writer.write_all(&oversized);
        });
        let error = read_reply(&mut reader, Instant::now() + Duration::from_secs(2))
            .expect_err("oversized IPC must fail");
        drop(reader);
        sender.join().expect("oversized response writer");
        assert!(error.contains("size limit"), "got: {error}");
    }

    #[test]
    #[cfg(not(target_os = "windows"))]
    fn ipc_reply_trickle_cannot_reset_the_shared_wall_deadline() {
        let (mut reader, mut writer) =
            std::os::unix::net::UnixStream::pair().expect("IPC socket pair");
        let sender = std::thread::spawn(move || {
            for _ in 0..50 {
                if writer.write_all(b"x").is_err() {
                    return;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        });
        let started = Instant::now();
        let error = read_reply(&mut reader, started + Duration::from_millis(120))
            .expect_err("trickled IPC must time out");
        let elapsed = started.elapsed();
        drop(reader);
        sender.join().expect("trickle writer");
        assert!(error.contains("timed out") || error.contains("wall deadline"));
        assert!(
            elapsed < Duration::from_millis(500),
            "trickle extended the wall deadline to {elapsed:?}"
        );
    }

    /// Typed transport with no running player returns an error rather than panicking.
    #[test]
    #[cfg(not(target_os = "windows"))]
    fn typed_transport_without_a_running_player_errors() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        // Ensure no player is parked from another test.
        stop();
        let err = set_paused(true).unwrap_err();
        assert!(err.contains("no player is running"), "got: {err}");
    }

    #[test]
    #[cfg(target_os = "windows")]
    fn windows_native_playback_stays_disabled_for_every_http_source() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        for url in [
            "http://127.0.0.1:11470/0123456789abcdef0123456789abcdef01234567/0",
            "https://cdn.example.com/movie.mkv",
        ] {
            let error = play(
                &std::env::temp_dir(),
                url,
                None,
                Some(TEST_AUTHORITY),
                None,
                sound::Policy::default(),
            )
            .unwrap_err();
            assert!(error.contains("bounded named-pipe IPC"), "got: {error}");
        }
        assert!(set_paused(true)
            .unwrap_err()
            .contains("disabled on Windows"));
    }

    #[test]
    fn relative_seek_rejects_non_finite_and_unbounded_offsets() {
        assert!(seek_relative(f64::NAN).is_err());
        assert!(seek_relative(f64::INFINITY).is_err());
        assert!(seek_relative(24.0 * 60.0 * 60.0 + 1.0).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn a_position_read_cannot_span_a_seek_on_the_same_player() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::{UnixListener, UnixStream};
        use std::thread;

        let _guard = TEST_GUARD.lock().unwrap_or_else(|e| e.into_inner());
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("clock");
        let listener = UnixListener::bind(&path).unwrap();
        listener.set_nonblocking(true).unwrap();
        let request = |expected: Value| -> UnixStream {
            let start = Instant::now();
            let stream = loop {
                match listener.accept() {
                    Ok((socket, _)) => break socket,
                    Err(e)
                        if e.kind() == std::io::ErrorKind::WouldBlock
                            && start.elapsed() < IPC_IO_TIMEOUT =>
                    {
                        thread::sleep(Duration::from_millis(1));
                    }
                    Err(e) => panic!("waiting for {expected}: {e}"),
                }
            };
            // An accepted socket can inherit the listener's nonblocking mode on macOS.
            stream.set_nonblocking(false).unwrap();
            stream.set_read_timeout(Some(IPC_IO_TIMEOUT)).unwrap();
            let mut line = String::new();
            BufReader::new(&stream).read_line(&mut line).unwrap();
            assert_eq!(
                serde_json::from_str::<Value>(&line).unwrap()["command"],
                expected
            );
            stream
        };
        let reply = |mut socket: UnixStream, data: Value| {
            writeln!(socket, "{}", json!({"error":"success","data":data})).unwrap();
        };
        let (tx, rx) = mpsc::channel();
        set_progress_sink(Box::new(move |g, t, d| tx.send((g, t, d)).unwrap()));
        let generation = NEXT_PLAYER_GENERATION.fetch_add(1, Ordering::SeqCst);
        let player = Player {
            supervisor: Arc::new(Mutex::new(None)),
            generation,
            embedded: false,
            seek_revision: 0,
            seeks_pending: 0,
            replay: Arc::default(),
            ipc_path: path,
            _ipc_directory: Some(directory),
        };
        assert!(PLAYER.lock().unwrap().replace(player).is_none());

        let reading = thread::spawn(report_position_now);
        reply(request(json!(["get_property", "time-pos"])), json!(96.0));
        let duration = request(json!(["get_property", "duration"]));
        let seek = thread::spawn(|| seek_relative(-60.0));
        let command = request(json!(["seek", -60.0, "relative"]));
        // There must be no property request while either seek is outstanding, even if one fails.
        let next_seek = thread::spawn(|| seek_relative(-20.0));
        let mut next = request(json!(["seek", -20.0, "relative"]));
        writeln!(next, "{}", json!({"error":"command failed"})).unwrap();
        assert!(next_seek.join().unwrap().is_err());
        report_position_now();
        assert!(matches!(listener.accept(), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock));
        reply(command, Value::Null);
        seek.join().unwrap().unwrap();
        reply(duration, json!(100.0));
        reading.join().unwrap();
        assert!(
            rx.try_recv().is_err(),
            "pre-seek progress escaped after rewind"
        );

        // This sample passed both property reads just before seek, then waited to enqueue.
        publish_position(generation, 0, 96_000, 100_000);
        assert!(
            rx.try_recv().is_err(),
            "late pre-seek sample reached the sink"
        );

        for seeking in [true, false] {
            let reading = thread::spawn(report_position_now);
            reply(request(json!(["get_property", "seeking"])), json!(seeking));
            if !seeking {
                reply(request(json!(["get_property", "time-pos"])), json!(36.0));
                reply(request(json!(["get_property", "duration"])), json!(100.0));
            }
            reading.join().unwrap();
            if seeking {
                assert!(rx.try_recv().is_err());
            }
        }
        assert_eq!(rx.try_recv().unwrap(), (generation, 36_000, 100_000));
        PLAYER.lock().unwrap().take();
        PROGRESS_SINK.write().unwrap().take();
    }

    #[test]
    fn stop_during_spawn_waits_then_removes_the_parked_child() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        stop();
        let (spawn_entered_tx, spawn_entered_rx) = mpsc::channel();
        let (release_spawn_tx, release_spawn_rx) = mpsc::channel();
        let (pid_tx, pid_rx) = mpsc::channel();
        let play_thread = std::thread::spawn(move || {
            run_lifecycle(&PLAYER_LIFECYCLE, || {
                spawn_entered_tx.send(()).expect("signal spawn entry");
                release_spawn_rx.recv().expect("release simulated spawn");
                let generation = NEXT_PLAYER_GENERATION.fetch_add(1, Ordering::SeqCst);
                let (player, pid) = spawn_dummy_player(generation);
                replace_player_recovering_poison(&PLAYER, player);
                set_state(PlayerState::Playing);
                pid_tx.send(pid).expect("publish dummy player pid");
            });
        });
        spawn_entered_rx.recv().expect("simulated spawn entered");

        let (stop_done_tx, stop_done_rx) = mpsc::channel();
        let stop_thread = std::thread::spawn(move || {
            stop();
            stop_done_tx.send(()).expect("signal stop completion");
        });
        assert!(
            stop_done_rx
                .recv_timeout(Duration::from_millis(100))
                .is_err(),
            "stop must not return while a play transition can still park a child"
        );

        release_spawn_tx.send(()).expect("release simulated spawn");
        let pid = pid_rx.recv().expect("dummy player pid");
        play_thread.join().expect("play transition thread");
        stop_done_rx
            .recv_timeout(Duration::from_secs(3))
            .expect("bounded serialized stop");
        stop_thread.join().expect("stop thread");
        assert!(
            PLAYER
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .is_none(),
            "stop must remove the child parked by the in-flight play"
        );
        assert!(!pid_is_alive(pid), "serialized stop must reap the child");
    }

    #[test]
    fn concurrent_play_transitions_never_overlap_or_kill_the_winner() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        stop();
        let (first_entered_tx, first_entered_rx) = mpsc::channel();
        let (release_first_tx, release_first_rx) = mpsc::channel();
        let (second_entered_tx, second_entered_rx) = mpsc::channel();
        let (first_pid_tx, first_pid_rx) = mpsc::channel();
        let (second_pid_tx, second_pid_rx) = mpsc::channel();

        let first = std::thread::spawn(move || {
            run_lifecycle(&PLAYER_LIFECYCLE, || {
                first_entered_tx.send(()).expect("first play entered");
                release_first_rx.recv().expect("release first play");
                let generation = NEXT_PLAYER_GENERATION.fetch_add(1, Ordering::SeqCst);
                let (player, pid) = spawn_dummy_player(generation);
                replace_player_recovering_poison(&PLAYER, player);
                set_state(PlayerState::Playing);
                first_pid_tx.send(pid).expect("first player pid");
            });
        });
        first_entered_rx
            .recv()
            .expect("first play transition entered");

        let second = std::thread::spawn(move || {
            run_lifecycle(&PLAYER_LIFECYCLE, || {
                second_entered_tx.send(()).expect("second play entered");
                stop_locked();
                let generation = NEXT_PLAYER_GENERATION.fetch_add(1, Ordering::SeqCst);
                let (player, pid) = spawn_dummy_player(generation);
                replace_player_recovering_poison(&PLAYER, player);
                set_state(PlayerState::Playing);
                second_pid_tx.send(pid).expect("second player pid");
            });
        });
        assert!(
            second_entered_rx
                .recv_timeout(Duration::from_millis(100))
                .is_err(),
            "a second play must wait for the first complete transition"
        );

        release_first_tx.send(()).expect("release first play");
        let first_pid = first_pid_rx.recv().expect("first player pid");
        first.join().expect("first play thread");
        second_entered_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("second play eventually enters");
        let second_pid = second_pid_rx.recv().expect("second player pid");
        second.join().expect("second play thread");

        assert!(
            !pid_is_alive(first_pid),
            "the serialized replacement must reap its predecessor"
        );
        assert!(
            pid_is_alive(second_pid),
            "an older play cannot run late cleanup against the newer winner"
        );
        stop();
        assert!(
            !pid_is_alive(second_pid),
            "test cleanup must reap the winning child"
        );
    }

    #[test]
    fn lifecycle_lock_recovers_after_poison() {
        let lock = Mutex::new(());
        let _ = std::panic::catch_unwind(|| {
            run_lifecycle(&lock, || panic!("deliberately poison lifecycle lock"));
        });
        let completed = run_lifecycle(&lock, || true);
        assert!(completed, "poison recovery must keep teardown reachable");
    }

    #[test]
    fn crashed_player_monitor_clears_playing_and_reaps_its_generation() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        stop();
        #[cfg(not(target_os = "windows"))]
        let child = Command::new("true").spawn().expect("spawn exiting player");
        #[cfg(target_os = "windows")]
        let child = Command::new("cmd")
            .args(["/C", "exit", "0"])
            .spawn()
            .expect("spawn exiting player");
        let generation = NEXT_PLAYER_GENERATION.fetch_add(1, Ordering::SeqCst);
        let supervisor = Arc::new(Mutex::new(Some(SupervisedChild::unsupervised(child))));
        let ipc_directory = tempfile::tempdir().expect("monitor IPC directory");
        replace_player_recovering_poison(
            &PLAYER,
            Player {
                supervisor: Arc::clone(&supervisor),
                generation,
                embedded: false,
                seek_revision: 0,
                seeks_pending: 0,
                replay: Arc::default(),
                ipc_path: ipc_directory.path().join("mpv.sock"),
                _ipc_directory: Some(ipc_directory),
            },
        );
        set_state(PlayerState::Playing);
        spawn_player_monitor(generation, supervisor, None).expect("start crash monitor");

        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            if PLAYER
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .is_none()
                && matches!(status(), PlayerState::Failed { .. })
            {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!("crashed player monitor left a stale Playing generation");
    }

    #[test]
    fn stale_monitor_exit_cannot_clear_a_newer_player_generation() {
        let _guard = TEST_GUARD
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        stop();
        let stale_supervisor = Arc::new(Mutex::new(None));
        let generation = NEXT_PLAYER_GENERATION.fetch_add(1, Ordering::SeqCst);
        let (winner, winner_pid) = spawn_dummy_player(generation);
        replace_player_recovering_poison(&PLAYER, winner);
        set_state(PlayerState::Playing);

        handle_player_exit(
            generation.saturating_sub(1),
            &stale_supervisor,
            PlayerState::Idle {
                reason: "eof".to_owned(),
                session_id: Some(generation.saturating_sub(1).to_string()),
            },
        );

        let parked_generation = PLAYER
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .as_ref()
            .map(|player| player.generation);
        assert_eq!(parked_generation, Some(generation));
        assert!(matches!(status(), PlayerState::Playing));
        assert!(pid_is_alive(winner_pid));
        stop();
    }

    #[test]
    fn poisoned_player_slot_still_retains_the_child_for_reaping() {
        let slot: Mutex<Option<Player>> = Mutex::new(None);
        let _ = std::panic::catch_unwind(|| {
            let _guard = slot.lock().expect("unpoisoned test slot");
            panic!("deliberately poison the player slot");
        });
        assert!(slot.is_poisoned(), "test must exercise the poisoned path");

        let (player, _) = spawn_dummy_player(1);
        assert!(
            replace_player_recovering_poison(&slot, player).is_none(),
            "empty poisoned slot should not replace another child"
        );

        let parked = slot
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
            .expect("child remains reachable after poisoned-slot recovery");
        terminate_player(parked);
    }
}

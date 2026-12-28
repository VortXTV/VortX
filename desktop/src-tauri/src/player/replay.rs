//! Session-bound replay over the existing private socket. Only the per-player
//! transport gate spans IPC. Stop and source replacement never wait for it.
use super::*;
use std::ops::Range;

pub(crate) mod scene;
pub(crate) mod tracks;

const A: &str = "file-local-options/ab-loop-a";
const B: &str = "file-local-options/ab-loop-b";
const UNAVAILABLE: &str = "replay unavailable";

#[derive(Default)]
pub(super) struct State {
    entry: AtomicU64,
    revoked: AtomicBool,
    // A pause may interrupt a slow A–B seek. Only a frame step requires the
    // pause state and the following command to be mutually exclusive.
    frame: Mutex<()>,
    tracks: Mutex<()>,
    range: RwLock<LoopState>,
    scenes: Mutex<scene::State>,
    sound: Mutex<sound::Policy>,
}

#[derive(Default)]
enum LoopState {
    #[default]
    Idle,
    Active {
        owner: u64,
        points: Range<f64>,
    },
    // The event stream can fail while the original file keeps playing. Retain
    // its identity for two more monitor ticks and later explicit user seeks.
    CleanupPending {
        owner: u64,
        ticks: u8,
    },
}

impl State {
    pub(super) fn with_sound(policy: sound::Policy) -> Self {
        Self {
            sound: Mutex::new(policy),
            ..Self::default()
        }
    }

    pub(super) fn revoke(&self) {
        self.revoked.store(true, Ordering::Release);
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Position {
    position_ms: u64,
    duration_ms: u64,
    paused: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    start_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    end_ms: Option<u64>,
}

struct Transport {
    generation: u64,
    revision: u64,
    entry: u64,
    path: PathBuf,
    state: Arc<State>,
    deadline: Instant,
}

impl Transport {
    fn capture(session: Option<&str>) -> Result<Self, String> {
        if !cfg!(unix) {
            return Err(UNAVAILABLE.into());
        }
        let slot = PLAYER.lock().map_err(|_| UNAVAILABLE)?;
        let player = slot.as_ref().ok_or("no player is running")?;
        let entry = player.replay.entry.load(Ordering::Acquire);
        if player.replay.revoked.load(Ordering::Acquire)
            || session.is_some_and(|id| {
                player.generation == 0 || id != player.generation.to_string() || entry == 0
            })
        {
            return Err(UNAVAILABLE.into());
        }
        Ok(Self {
            generation: player.generation,
            revision: player.seek_revision,
            entry,
            path: player.ipc_path.clone(),
            state: Arc::clone(&player.replay),
            deadline: Instant::now() + IPC_IO_TIMEOUT,
        })
    }

    fn current(&self, player: &Player) -> bool {
        self.generation == player.generation
            && Arc::ptr_eq(&self.state, &player.replay)
            && !self.state.revoked.load(Ordering::Acquire)
    }

    fn check(&self, same_clock: bool) -> Result<(), String> {
        let slot = PLAYER.lock().map_err(|_| UNAVAILABLE)?;
        slot.as_ref()
            .filter(|p| {
                self.current(p)
                    && self.state.entry.load(Ordering::Acquire) == self.entry
                    && (!same_clock || self.revision == p.seek_revision && p.seeks_pending == 0)
            })
            .map(|_| ())
            .ok_or_else(|| UNAVAILABLE.into())
    }

    // Reuse the progress reporter's invalidation protocol, including on failure.
    fn moving(&self, operation: impl FnOnce() -> Result<(), String>) -> Result<(), String> {
        {
            let mut slot = PLAYER.lock().map_err(|_| UNAVAILABLE)?;
            let player = slot
                .as_mut()
                .filter(|p| self.current(p))
                .ok_or(UNAVAILABLE)?;
            player.seek_revision = player.seek_revision.wrapping_add(1);
            player.seeks_pending += 1;
        }
        let result = operation();
        let mut slot = PLAYER.lock().map_err(|_| UNAVAILABLE)?;
        let player = slot
            .as_mut()
            .filter(|p| p.generation == self.generation)
            .ok_or(UNAVAILABLE)?;
        player.seeks_pending -= 1;
        if !self.current(player) {
            return Err(UNAVAILABLE.into());
        }
        result
    }

    fn exchange(&self, command: Value, deadline: Instant) -> Result<Value, String> {
        self.check(false)?;
        if Instant::now() >= deadline {
            return Err(UNAVAILABLE.into());
        }
        let request = json!({"command":command,"request_id":1});
        let (mut reply, _, _) =
            send_and_observe_until(&self.path, &request, deadline).map_err(|_| UNAVAILABLE)?;
        self.check(false)?;
        if reply["request_id"] != 1 {
            return Err(UNAVAILABLE.into());
        }
        Ok(reply["data"].take())
    }

    fn get(&self, key: &str) -> Result<Value, String> {
        self.exchange(json!(["get_property", key]), self.deadline)
    }

    fn playing(&self, owner: u64, deadline: Instant) -> Result<bool, String> {
        let get = |key| self.exchange(json!(["get_property", key]), deadline);
        Ok(owner != 0
            && (self.entry == 0 || self.entry == owner)
            && get("playlist-count")? == 1
            && get("playlist/0/id")? == owner
            && get("playlist-playing-pos")? == 0)
    }

    fn sample(&self, frame: bool) -> Result<Position, String> {
        self.check(true)?;
        if !self.playing(self.entry, self.deadline)?
            || self.get("seekable")? != true
            || self.get("partially-seekable")? != false
            || self.get("seeking")? != false
            || frame
                && (self.get("video-params/w")?.as_u64().unwrap_or(0) == 0
                    || self.get("current-tracks/video/image")? != false)
        {
            return Err(UNAVAILABLE.into());
        }
        let duration = self.get("duration")?.as_f64().ok_or(UNAVAILABLE)?;
        let time = self.get("time-pos")?.as_f64().ok_or(UNAVAILABLE)?;
        if !(0.001..=MAX_START_SECONDS).contains(&duration)
            || !(0.0..duration).contains(&time)
            || self.get("eof-reached")? != false
            || self.get("playback-abort")? != false
            || self.get("seeking")? != false
        {
            return Err(UNAVAILABLE.into());
        }
        let paused = self.get("pause")?.as_bool().ok_or(UNAVAILABLE)?;
        self.check(true)?;
        Ok(Position {
            position_ms: (time * 1000.0) as u64,
            duration_ms: (duration * 1000.0) as u64,
            paused,
            start_ms: None,
            end_ms: None,
        })
    }

    fn clear(&self, range: &mut LoopState) -> Result<(), String> {
        let owner = match *range {
            LoopState::Idle => self.entry,
            LoopState::Active { owner, .. } => {
                *range = LoopState::CleanupPending { owner, ticks: 2 };
                owner
            }
            LoopState::CleanupPending { owner, .. } => owner,
        };
        let mut result = Ok(());
        for key in [B, A] {
            // A retained first row does not prove ownership. Check the playing
            // row immediately before each write, even after a partial failure.
            let deadline = Instant::now() + Duration::from_millis(250);
            if !self.playing(owner, deadline)? {
                *range = LoopState::Idle;
                return Err(UNAVAILABLE.into());
            }
            let disable = self.exchange(json!(["set_property", key, "no"]), deadline);
            result = result.and(disable.map(|_| ()));
        }
        if result.is_ok() {
            *range = LoopState::Idle;
        }
        result
    }

    fn install(&self, points: &Range<f64>) -> Result<(), String> {
        let send = |command| {
            if !self.playing(self.entry, self.deadline)? {
                return Err(UNAVAILABLE.into());
            }
            self.exchange(command, self.deadline).map(|_| ())
        };
        send(json!(["set_property", B, "no"]))?;
        send(json!(["set_property", A, points.start]))?;
        send(json!(["seek", points.start, "absolute+exact"]))?;
        // A successful seek reply means queued. Arm B only after the live clock
        // reaches A, so a failed seek cannot spin a loop at the old position.
        loop {
            if self.get("seeking")? == false {
                let now = self.get("time-pos")?.as_f64().ok_or(UNAVAILABLE)?;
                if (points.start - 0.15..points.start + 0.75).contains(&now) {
                    break;
                }
            }
            if Instant::now() >= self.deadline {
                return Err(UNAVAILABLE.into());
            }
            std::thread::sleep(Duration::from_millis(40));
        }
        if self.get("eof-reached")? != false {
            return Err(UNAVAILABLE.into());
        }
        send(json!(["set_property", B, points.end]))
    }
}

pub(crate) fn position(session: &str) -> Result<Position, String> {
    let player = Transport::capture(Some(session))?;
    let mut range = player.state.range.try_write().map_err(|_| UNAVAILABLE)?;
    let mut sample = player.sample(false)?;
    if let LoopState::Active { points, .. } = &*range {
        // The user may also clear or change the points in mpv's own window.
        let matches = |value: Value, expected: f64| {
            value.as_f64().is_some_and(|v| (v - expected).abs() < 0.001)
        };
        if matches(player.get(A)?, points.start) && matches(player.get(B)?, points.end) {
            sample.start_ms = Some((points.start * 1000.0).round() as u64);
            sample.end_ms = Some((points.end * 1000.0).round() as u64);
        } else {
            *range = LoopState::Idle;
        }
    }
    Ok(sample)
}

pub(crate) fn step_frame(session: &str) -> Result<(), String> {
    let player = Transport::capture(Some(session))?;
    let _gate = player.state.range.try_write().map_err(|_| UNAVAILABLE)?;
    let _frame = player.state.frame.try_lock().map_err(|_| UNAVAILABLE)?;
    if !player.sample(true)?.paused {
        return Err("pause the video before stepping".into());
    }
    player.moving(|| {
        if !player.playing(player.entry, player.deadline)? || player.get("pause")? != true {
            return Err(UNAVAILABLE.into());
        }
        player
            .exchange(json!(["frame-step"]), player.deadline)
            .map(|_| ())
    })
}

pub(crate) fn set_range(session: &str, start: Option<f64>, end: Option<f64>) -> Result<(), String> {
    let player = Transport::capture(Some(session))?;
    let mut range = player.state.range.write().map_err(|_| UNAVAILABLE)?;
    let sample = player.sample(false);
    if !matches!(*range, LoopState::Idle) || start.is_none() && end.is_none() {
        player.clear(&mut range)?;
    }
    let sample = sample?;
    let (a, b) = match (start, end) {
        (None, None) => return Ok(()),
        (Some(a), Some(b))
            if a.is_finite()
                && a >= 0.0
                && b.is_finite()
                && b - a >= 2000.0
                && b < (sample.duration_ms * 95 / 100) as f64 =>
        {
            (a, b)
        }
        _ => return Err("invalid replay range".into()),
    };
    let points = a / 1000.0..b / 1000.0;
    *range = LoopState::Active {
        owner: player.entry,
        points: points.clone(),
    };
    let result = player.moving(|| player.install(&points));
    if result.is_err() {
        let _ = player.clear(&mut range);
    }
    result
}

#[cfg(unix)]
pub(super) fn set_paused(paused: bool) -> Result<(), String> {
    let player = Transport::capture(None)?;
    let _frame = player.state.frame.lock().map_err(|_| UNAVAILABLE)?;
    if player.state.revoked.load(Ordering::Acquire) {
        return Err(UNAVAILABLE.into());
    }
    send_ipc(
        &player.path,
        &json!({"command":["set_property","pause",paused]}),
    )
    .map(|_| ())
}

#[cfg(unix)]
pub(super) fn seek_relative(seconds: f64) -> Result<(), String> {
    let player = Transport::capture(None)?;
    let seek =
        |flags| send_ipc(&player.path, &json!({"command":["seek",seconds,flags]})).map(|_| ());
    let gate = player.state.range.read().map_err(|_| UNAVAILABLE)?;
    if matches!(*gate, LoopState::Idle) {
        return player.moving(|| seek("relative"));
    }
    drop(gate);
    let mut range = player.state.range.write().map_err(|_| UNAVAILABLE)?;
    player.moving(|| {
        if matches!(*range, LoopState::CleanupPending { .. }) {
            // Ordinary transport remains available if proof is still missing.
            let _ = player.clear(&mut range);
        } else if let LoopState::Active { points, .. } = &*range {
            let now = player.get("time-pos").ok().and_then(|v| v.as_f64());
            if now.is_some_and(|time| points.contains(&(time + seconds))) {
                return seek("relative+exact");
            }
            player.clear(&mut range)?;
        }
        seek("relative")
    })
}

// Apply attenuation independently of the keyboard/OSC slider, including when
// a receiver falls back to PCM. Never renegotiate codecs or write device volume.
pub(crate) fn set_sound(session: &str, policy: sound::Policy) -> Result<(), String> {
    let unavailable = "sound unavailable";
    let mut player = Transport::capture(Some(session)).map_err(|_| unavailable)?;
    player.deadline = Instant::now() + Duration::from_millis(350);
    let mut current = player.state.sound.try_lock().map_err(|_| unavailable)?;
    if !current.same_receiver(policy) || !player.playing(player.entry, player.deadline)? {
        return Err(unavailable.into());
    }
    let gain = policy.gain_db();
    player.exchange(
        json!(["set_property", "replaygain-fallback", gain]),
        player.deadline,
    )?;
    let measured = player
        .get("replaygain-fallback")?
        .as_f64()
        .ok_or(unavailable)?;
    if (gain - measured).abs() >= 0.001 {
        return Err(unavailable.into());
    }
    *current = policy;
    Ok(())
}

// The loadfile connection is the source of truth for file identity. Also
// reconcile seeks from mpv's own window (keyboard, seek bar) on restart.
pub(super) fn observe(generation: u64, events: &mut PlaybackEvents) {
    let Ok(mut player) = Transport::capture(None) else {
        return;
    };
    if player.generation != generation {
        return;
    }
    let entry = match events.phase {
        FilePhase::Loaded(id)
            if !events.closed && events.expected.is_none_or(|expected| expected == id) =>
        {
            id
        }
        _ => 0,
    };
    player.state.entry.store(entry, Ordering::Release);
    player.entry = entry;
    let Ok(mut range) = player.state.range.try_write() else {
        return;
    };
    scene::observe(&player, matches!(*range, LoopState::Idle));
    match &mut *range {
        LoopState::Active { owner, .. } if *owner != entry => {
            let _ = player.clear(&mut range);
            return;
        }
        LoopState::CleanupPending { owner, ticks } => {
            if entry != 0 && entry != *owner {
                *range = LoopState::Idle;
            } else if *ticks > 0 {
                *ticks -= 1;
                let _ = player.clear(&mut range);
            }
            return;
        }
        _ => (),
    }
    if entry == 0 || !events.restarted {
        return;
    }
    events.restarted = false;
    if let LoopState::Active { points, .. } = &*range {
        player.deadline = Instant::now() + Duration::from_millis(250);
        if player.get("seeking").ok() == Some(json!(true)) {
            return;
        }
        let time = player.get("time-pos").ok().and_then(|v| v.as_f64());
        if !time.is_some_and(|t| (points.start - 0.15..points.end).contains(&t)) {
            let _ = player.clear(&mut range);
        }
    }
}

#[cfg(all(test, unix))]
mod tests;

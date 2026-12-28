//! One file's explicit marks. The existing supervisor consumes mpv property events.
//! No media addresses, viewer identifiers, arbitrary text or transport keys cross the command.
use super::*;

#[derive(serde::Deserialize, Clone, Copy, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Warn,
    Mute,
    Skip,
}

#[derive(serde::Deserialize, Clone, Copy, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Range {
    start_ms: u64,
    end_ms: u64,
    kind: Kind,
}

struct Watch(IpcStream, PlaybackEvents);

impl Watch {
    fn new(player: &Transport, property: &str) -> Result<Self, String> {
        player.check(false)?;
        let request = json!({"command":["observe_property",1,property],"request_id":1});
        let (reply, stream, events) =
            send_and_observe_until(&player.path, &request, player.deadline)
                .map_err(|_| UNAVAILABLE)?;
        if reply["request_id"] != 1 {
            return Err(UNAVAILABLE.into());
        }
        player.check(false)?;
        Ok(Self(stream, events))
    }
    fn read(&mut self) -> bool {
        self.1.poll(&mut self.0);
        !self.1.closed && self.1.phase != FilePhase::Invalid
    }
}

#[derive(Default)]
pub(super) struct State {
    revision: u64,
    owner: u64,
    duration: u64,
    ranges: Vec<Range>,
    clock: Option<Watch>,
    borrowed: Option<Watch>,
    inside: Option<usize>,
    jumped: bool,
}

impl State {
    fn release(&mut self, player: &Transport) -> Result<(), String> {
        let Some(watch) = self.borrowed.as_mut() else {
            return Ok(());
        };
        if watch.read()
            && !watch.1.scene_unmuted
            && player.playing(self.owner, player.deadline)?
            && player.get("mute")? == true
        {
            if !player.playing(self.owner, player.deadline)? {
                return Err(UNAVAILABLE.into());
            }
            player.exchange(json!(["set_property", "mute", false]), player.deadline)?;
        }
        self.borrowed = None;
        Ok(())
    }
    fn row(&self, time_ms: u64) -> Option<usize> {
        self.ranges
            .iter()
            .position(|r| (r.start_ms..r.end_ms).contains(&time_ms))
    }

    fn enter(
        &mut self,
        player: &Transport,
        row: Range,
        sample: Position,
        allow_skip: bool,
    ) -> Result<(), String> {
        let write = |command| {
            if !player.playing(self.owner, player.deadline)? {
                return Err(UNAVAILABLE.into());
            }
            player.exchange(command, player.deadline).map(|_| ())
        };
        let warn = || {
            write(json!([
                "show-text",
                "Personal warning · You marked this scene.",
                3000
            ]))
        };
        match row.kind {
            Kind::Warn => warn(),
            Kind::Mute => {
                if player.get("mute")? != false {
                    return Ok(());
                }
                let watch = Watch::new(player, "mute")?;
                if player.get("mute")? != false {
                    return Ok(());
                }
                write(json!(["set_property", "mute", true]))?;
                self.borrowed = Some(watch);
                Ok(())
            }
            Kind::Skip => {
                if !allow_skip
                    || sample.paused
                    || row.end_ms >= self.duration * 95 / 100
                    || self.duration - row.end_ms <= 2000
                {
                    return warn();
                }
                // A named chapter may itself be a stinger or a credit. The native
                // transport has no story metadata to prove the entire chapter safe.
                let chapters = player.get("chapter-list")?;
                let Some(rows) = chapters.as_array() else {
                    return warn();
                };
                let mut named = false;
                let mut previous = 0;
                for chapter in rows {
                    let Some(time) = chapter["time"]
                        .as_f64()
                        .filter(|v| v.is_finite() && *v >= 0.0)
                    else {
                        return warn();
                    };
                    let ms = (time * 1000.0) as u64;
                    if ms < previous || (row.start_ms..row.end_ms).contains(&ms) {
                        return warn();
                    }
                    if ms < row.start_ms {
                        named = chapter["title"]
                            .as_str()
                            .is_some_and(|label| !label.trim().is_empty());
                    }
                    previous = ms;
                }
                if named || player.get(A)? != "no" || player.get(B)? != "no" {
                    return warn();
                }
                player.check(true)?;
                if player.get("seeking")? != false || player.get("pause")? != false {
                    return Ok(());
                }
                let now = player.get("time-pos")?.as_f64().ok_or(UNAVAILABLE)? * 1000.0;
                if !(row.start_ms as f64..row.end_ms as f64).contains(&now) {
                    return Ok(());
                }
                player.moving(|| {
                    write(json!([
                        "seek",
                        row.end_ms as f64 / 1000.0,
                        "absolute+exact"
                    ]))
                })
            }
        }
    }
}

pub(crate) fn set(
    session: &str,
    revision: u64,
    duration: u64,
    ranges: Vec<Range>,
) -> Result<(), String> {
    if revision == 0
        || ranges.len() > 100
        || duration > (MAX_START_SECONDS * 1000.0) as u64
        || ranges.iter().enumerate().any(|(i, r)| {
            r.end_ms > duration
                || r.end_ms.saturating_sub(r.start_ms) < 1000
                || (i > 0 && r.start_ms < ranges[i - 1].end_ms)
        })
    {
        return Err(UNAVAILABLE.into());
    }
    let player = Transport::capture(Some(session))?;
    let mut state = player.state.scenes.lock().map_err(|_| UNAVAILABLE)?;
    if revision <= state.revision {
        return Err(UNAVAILABLE.into());
    }
    state.revision = revision;
    // An edit to another row must never restart an active warning or contest
    // an unmute on the current visit. Keep the same subscription in that case.
    if state.owner == player.entry && state.duration == duration && state.clock.is_some() {
        if let Some(active) = state.inside.and_then(|i| state.ranges.get(i)) {
            if let Some(index) = ranges.iter().position(|row| row == active) {
                state.inside = Some(index);
                state.ranges = ranges;
                return Ok(());
            }
        }
    }
    state.clock = None;
    state.ranges.clear();
    state.inside = None;
    state.release(&player)?;
    if ranges.is_empty() {
        return Ok(());
    }
    if player.sample(false)?.duration_ms != duration {
        return Err(UNAVAILABLE.into());
    }
    let watch = Watch::new(&player, "time-pos")?;
    state.owner = player.entry;
    state.ranges = ranges;
    state.duration = duration;
    state.clock = Some(watch);
    state.jumped = true;
    Ok(())
}

// Read the private subscription on an existing monitor tick. Position reads and writes
// are revalidated only at transitions, never once per frame or on a progress timer.
pub(super) fn observe(player: &Transport, idle: bool) {
    let Ok(mut state) = player.state.scenes.try_lock() else {
        return;
    };
    let Some(clock) = state.clock.as_mut() else {
        if state.borrowed.is_some() {
            let _ = state.release(player);
        }
        return;
    };
    if !clock.read() || player.entry == 0 || player.entry != state.owner {
        state.clock = None;
        let _ = state.release(player);
        return;
    }
    let clock = &mut state.clock.as_mut().unwrap().1;
    let position = clock.scene_position.take();
    let seek = std::mem::take(&mut clock.scene_seek);
    state.jumped |= seek;
    if seek {
        state.inside = None;
        let _ = state.release(player);
    }
    let Some(time) = position.filter(|v| v.is_finite() && *v >= 0.0) else {
        return;
    };
    let index = state.row((time * 1000.0) as u64);
    if !state.jumped && index == state.inside {
        return;
    }
    if state.release(player).is_err() {
        return;
    }
    state.inside = None;
    if !state.jumped && index.is_none() {
        return;
    }
    // A seek can publish intermediate positions even outside every marked range.
    // Keep the jump guard until the decoder and the subscription agree on a visit.
    let Ok(sample) = player.sample(false) else {
        return;
    };
    if sample.duration_ms != state.duration || state.row(sample.position_ms) != index {
        return;
    }
    let jumped = std::mem::take(&mut state.jumped);
    // Claim a settled visit once, before attempting any write. A failed mutation
    // must not compete with a later manual mute change or repeat a warning.
    state.inside = index;
    if let Some(index) = index {
        let row = state.ranges[index];
        let _ = state.enter(player, row, sample, idle && !jumped);
    }
}

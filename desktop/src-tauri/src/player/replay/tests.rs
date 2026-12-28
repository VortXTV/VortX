use super::*;
use std::io::{BufRead, BufReader};
use std::os::unix::net::{UnixListener, UnixStream};

const SESSION: &str = "91";

#[derive(Default)]
struct Peer {
    properties: Value,
    commands: Vec<Value>,
    fail: Option<Value>,
    change_owner_on: Option<Value>,
    switch_row_after: Option<Value>,
    skip_seek: bool,
    skip_track: bool,
    revoke_on: Option<Value>,
    watches: Vec<(String, UnixStream)>,
}

impl Peer {
    fn writes(&self) -> Vec<Value> {
        self.commands
            .iter()
            .filter(|cmd| cmd[0] != "get_property")
            .cloned()
            .collect()
    }
}

struct Fixture {
    peer: Arc<Mutex<Peer>>,
    thread: Option<std::thread::JoinHandle<()>>,
    _guard: std::sync::MutexGuard<'static, ()>,
}

impl Fixture {
    fn new() -> Self {
        let guard = super::super::tests::TEST_GUARD
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("replay");
        let listener = UnixListener::bind(&path).unwrap();
        let player = Player {
            supervisor: Arc::new(Mutex::new(None)),
            generation: 91,
            seek_revision: 0,
            seeks_pending: 0,
            ipc_path: path,
            embedded: false,
            replay: Arc::default(),
            _ipc_directory: Some(dir),
        };
        assert!(PLAYER.lock().unwrap().replace(player).is_none());
        observe(
            91,
            &mut PlaybackEvents {
                phase: FilePhase::Loaded(3),
                expected: Some(3),
                ..Default::default()
            },
        );
        let peer = Arc::new(Mutex::new(Peer {
            properties: json!({
                "playlist/0/id":3, "playlist-count":1, "playlist-playing-pos":0,
                "seekable":true, "partially-seekable":false, "seeking":false,
                "eof-reached":false, "playback-abort":false,
                "time-pos":6.125, "duration":100.5, "pause":true,
                "video-params/w":1920, "current-tracks/video/image":false,
            }),
            ..Default::default()
        }));
        let fake = Arc::clone(&peer);
        let thread = std::thread::spawn(move || {
            for stream in listener.incoming() {
                let mut stream = stream.unwrap();
                // The client's deadline can expire after connect, before the request.
                if stream.set_read_timeout(Some(IPC_IO_TIMEOUT)).is_err() {
                    continue;
                }
                let mut line = String::new();
                let count = BufReader::new(&stream).read_line(&mut line).unwrap();
                if count == 0 {
                    continue;
                }
                if line == "\n" {
                    return;
                }
                let req: Value = serde_json::from_str(&line).unwrap();
                let cmd = &req["command"];
                // Even a synchronous late reply must not deadlock stop or source replacement.
                let mut slot = PLAYER.lock().unwrap();
                let mut p = fake.lock().unwrap();
                p.commands.push(cmd.clone());
                if p.change_owner_on.as_ref() == Some(cmd) {
                    slot.as_mut().unwrap().generation += 1;
                }
                if p.revoke_on.as_ref() == Some(cmd) {
                    slot.as_ref().unwrap().replay.revoke();
                }
                let mut data = Value::Null;
                let fail = p.fail.as_ref() == Some(cmd);
                if !fail {
                    match cmd[0].as_str().unwrap() {
                        "get_property" => {
                            let key = cmd[1].as_str().unwrap();
                            data = p.properties.get(key).expect("unexpected property").clone();
                        }
                        "set_property"
                            if cmd[1] == "file-local-options/aid"
                                || cmd[1] == "file-local-options/sid" =>
                        {
                            if !p.skip_track {
                                let kind = if cmd[1] == "file-local-options/aid" {
                                    "audio"
                                } else {
                                    "sub"
                                };
                                for row in p.properties["track-list"].as_array_mut().unwrap() {
                                    if row["type"] == kind {
                                        row["selected"] = json!(row["id"] == cmd[2]);
                                    }
                                }
                            }
                        }
                        "set_property" => p.properties[cmd[1].as_str().unwrap()] = cmd[2].clone(),
                        "seek" if cmd[2] == "absolute+exact" && !p.skip_seek => {
                            p.properties["time-pos"] = cmd[1].clone()
                        }
                        "observe_property" => {
                            p.watches.push((
                                cmd[2].as_str().unwrap().into(),
                                stream.try_clone().unwrap(),
                            ));
                        }
                        "seek" | "frame-step" | "show-text" => (),
                        _ => panic!("unexpected command"),
                    }
                }
                if p.switch_row_after.as_ref() == Some(cmd) {
                    p.properties["playlist-count"] = json!(2);
                    p.properties["playlist-playing-pos"] = json!(1);
                }
                let error = if fail { "private failure" } else { "success" };
                writeln!(
                    stream,
                    "{}",
                    json!({"error":error,"data":data,"request_id":req["request_id"]})
                )
                .unwrap();
            }
        });
        Self {
            peer,
            thread: Some(thread),
            _guard: guard,
        }
    }

    fn peer(&self) -> std::sync::MutexGuard<'_, Peer> {
        self.peer.lock().unwrap()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let player = PLAYER.lock().unwrap().take().unwrap();
        let mut close = UnixStream::connect(&player.ipc_path).ok();
        if let Some(socket) = &mut close {
            let _ = writeln!(socket);
        }
        let result = self.thread.take().unwrap().join();
        if !std::thread::panicking() {
            result.unwrap();
        }
    }
}

fn set() -> Result<(), String> {
    set_range(SESSION, Some(4_125.0), Some(6_125.0))
}

#[test]
fn replay_position_is_precise_private_and_bound_to_the_loaded_entry() {
    let f = Fixture::new();
    for stale in ["", "90", "091", "91 ", "+91", "0"] {
        assert!(position(stale).is_err());
        assert!(step_frame(stale).is_err());
        assert!(set_range(stale, None, None).is_err());
    }
    assert!(f.peer().commands.is_empty());
    assert_eq!(
        serde_json::to_value(position(SESSION).unwrap()).unwrap(),
        json!({"positionMs":6125,"durationMs":100500,"paused":true})
    );
    for (key, bad) in [
        ("playlist/0/id", json!(4)),
        ("playlist-count", json!(2)),
        ("playlist-playing-pos", json!(-1)),
        ("seekable", json!(false)),
        ("partially-seekable", json!(true)),
        ("seeking", json!(true)),
        ("eof-reached", json!(true)),
        ("playback-abort", json!(true)),
        ("time-pos", json!(-0.1)),
        ("duration", json!(0)),
        ("time-pos", json!(100.5)),
        ("time-pos", Value::Null),
        ("pause", json!("yes")),
    ] {
        let old = f.peer().properties[key].take();
        f.peer().properties[key] = bad;
        assert!(position(SESSION).is_err(), "{key}");
        assert!(set().is_err(), "{key}");
        assert!(step_frame(SESSION).is_err(), "{key}");
        f.peer().properties[key] = old;
    }
    assert!(f.peer().writes().is_empty());
    observe(
        91,
        &mut PlaybackEvents {
            phase: FilePhase::Ended(3),
            ..Default::default()
        },
    );
    assert!(position(SESSION).is_err());
    assert!(set().is_err());
    assert!(step_frame(SESSION).is_err());
}

#[test]
fn frame_step_needs_actual_paused_video_and_never_guesses_a_rate() {
    let f = Fixture::new();
    f.peer().properties["pause"] = json!(false);
    assert!(step_frame(SESSION).is_err());
    f.peer().properties["pause"] = json!(true);
    f.peer().properties["video-params/w"] = Value::Null;
    assert!(step_frame(SESSION).is_err());
    f.peer().properties["video-params/w"] = json!(1920);
    f.peer().properties["current-tracks/video/image"] = json!(true);
    assert!(step_frame(SESSION).is_err());
    f.peer().properties["current-tracks/video/image"] = json!(false);
    step_frame(SESSION).unwrap();
    assert_eq!(f.peer().writes(), [json!(["frame-step"])]);
    assert_eq!(f.peer().properties["pause"], true);
    let slot = PLAYER.lock().unwrap();
    assert!(slot.as_ref().unwrap().seek_revision > 0);
    assert_eq!(slot.as_ref().unwrap().seeks_pending, 0);
}

#[test]
fn invalid_ranges_are_never_sent_and_near_end_is_reserved_for_completion() {
    let f = Fixture::new();
    for (a, b) in [
        (None, Some(3500.0)),
        (Some(0.0), None),
        (Some(-1.0), Some(3500.0)),
        (Some(2.0), Some(2001.0)),
        (Some(2000.0), Some(1000.0)),
        (Some(0.0), Some(95_475.0)),
        (Some(0.0), Some(100_501.0)),
        (Some(f64::NAN), Some(4000.0)),
        (Some(0.0), Some(f64::INFINITY)),
    ] {
        assert!(set_range(SESSION, a, b).is_err());
    }
    assert!(f.peer().writes().is_empty());
    set_range(SESSION, Some(0.0), Some(2000.0)).unwrap();
    assert!(f
        .peer()
        .writes()
        .contains(&json!(["seek", 0.0, "absolute+exact"])));
}

#[test]
fn file_local_range_seeks_once_and_explicit_clear_removes_both_points() {
    let f = Fixture::new();
    set().unwrap();
    let writes = f.peer().writes();
    assert!(writes.contains(&json!(["set_property", A, 4.125])));
    assert!(writes.contains(&json!(["set_property", B, 6.125])));
    assert_eq!(
        writes
            .iter()
            .filter(|cmd| cmd[0] == "seek")
            .collect::<Vec<_>>(),
        [&json!(["seek", 4.125, "absolute+exact"])]
    );
    assert_eq!(f.peer().properties["time-pos"], 4.125);
    assert_eq!(f.peer().properties["pause"], true);
    let sample = serde_json::to_value(position(SESSION).unwrap()).unwrap();
    assert_eq!(sample["startMs"], 4125);
    assert_eq!(sample["endMs"], 6125);
    set_range(SESSION, None, None).unwrap();
    assert!(serde_json::to_value(position(SESSION).unwrap())
        .unwrap()
        .get("startMs")
        .is_none());
    assert_eq!(f.peer().properties[A], "no");
    assert_eq!(f.peer().properties[B], "no");
}

#[test]
fn partial_failure_clears_both_points_and_never_leaks_ipc_errors() {
    let f = Fixture::new();
    for failed in [
        json!(["set_property", A, 4.125]),
        json!(["set_property", B, 6.125]),
        json!(["seek", 4.125, "absolute+exact"]),
    ] {
        f.peer().fail = Some(failed);
        let error = set().unwrap_err();
        assert!(!error.contains("private"));
        assert_eq!(f.peer().properties[A], "no");
        assert_eq!(f.peer().properties[B], "no");
    }
    assert_eq!(PLAYER.lock().unwrap().as_ref().unwrap().seeks_pending, 0);
}

#[test]
fn a_relative_seek_outside_the_range_disarms_it_before_moving() {
    let f = Fixture::new();
    set().unwrap();
    seek_relative(0.25).unwrap();
    assert_eq!(f.peer().properties[A], 4.125);
    assert_eq!(f.peer().properties[B], 6.125);
    for offset in [-1.0, 10.0] {
        seek_relative(offset).unwrap();
        assert_eq!(f.peer().properties[A], "no");
        assert_eq!(f.peer().properties[B], "no");
        assert_eq!(f.peer().writes().last().unwrap()[0], "seek");
        set().unwrap();
    }
    f.peer().properties["time-pos"] = json!(36.0);
    let mut events = PlaybackEvents {
        phase: FilePhase::Loaded(3),
        ..Default::default()
    };
    events.event(&json!({"event":"playback-restart"}));
    observe(91, &mut events);
    assert_eq!(f.peer().properties[A], "no");
    assert_eq!(f.peer().properties[B], "no");
}

#[test]
fn source_replaced_mid_read_never_receives_an_old_mutation() {
    let f = Fixture::new();
    f.peer().change_owner_on = Some(json!(["get_property", "pause"]));
    assert!(step_frame(SESSION).is_err());
    assert!(f.peer().writes().is_empty());
    assert!(position(SESSION).is_err());
    assert!(set().is_err());
}

#[test]
fn a_queued_seek_that_never_lands_cannot_arm_b_or_block_pause() {
    let f = Fixture::new();
    f.peer().skip_seek = true;
    let pending = std::thread::spawn(set);
    let until = Instant::now() + IPC_IO_TIMEOUT;
    while !f.peer().writes().iter().any(|cmd| cmd[0] == "seek") {
        assert!(Instant::now() < until);
        std::thread::sleep(Duration::from_millis(2));
    }
    assert!(step_frame(SESSION).is_err());
    assert!(position(SESSION).is_err());
    set_paused(true).unwrap();
    let pause_accepted_while_pending = !pending.is_finished();
    assert!(pending.join().unwrap().is_err());
    assert!(pause_accepted_while_pending);
    assert_eq!(f.peer().properties[A], "no");
    assert_eq!(f.peer().properties[B], "no");
    let writes = f.peer().writes();
    assert_eq!(writes.iter().filter(|cmd| cmd[0] == "seek").count(), 1);
    assert!(!writes.contains(&json!(["set_property", B, 6.125])));
}

#[test]
fn a_revoked_session_and_an_ambiguous_source_cannot_issue_commands() {
    let f = Fixture::new();
    observe(
        91,
        &mut PlaybackEvents {
            phase: FilePhase::Loading(3),
            ..Default::default()
        },
    );
    assert!(position(SESSION).is_err());
    observe(
        91,
        &mut PlaybackEvents {
            phase: FilePhase::Loaded(4),
            expected: Some(3),
            ..Default::default()
        },
    );
    assert!(set().is_err());
    observe(
        91,
        &mut PlaybackEvents {
            phase: FilePhase::Loaded(3),
            expected: Some(3),
            ..Default::default()
        },
    );
    f.peer().revoke_on = Some(json!(["get_property", "pause"]));
    assert!(set().is_err());
    assert!(step_frame(SESSION).is_err());
    assert!(position(SESSION).is_err());
    assert!(f.peer().writes().is_empty());
}

#[test]
fn an_invalidated_loop_cannot_block_ordinary_transport_or_leak_into_a_new_file() {
    let f = Fixture::new();
    set().unwrap();
    observe(
        91,
        &mut PlaybackEvents {
            phase: FilePhase::Invalid,
            ..Default::default()
        },
    );
    assert!(position(SESSION).is_err());
    assert_eq!(f.peer().properties[B], "no");
    assert_eq!(f.peer().properties[A], "no");
    seek_relative(8.0).unwrap();
    assert_eq!(
        f.peer().writes().last().unwrap(),
        &json!(["seek", 8.0, "relative"])
    );
}

#[test]
fn replay_point_accepts_only_numbers_or_explicit_null() {
    let parse = |value| serde_json::from_value::<crate::ReplayPoint>(value);
    assert_eq!(parse(Value::Null).unwrap().milliseconds(), None);
    assert_eq!(parse(json!(4_125)).unwrap().milliseconds(), Some(4125.0));
    for bad in [
        json!(true),
        json!("3"),
        json!([]),
        json!({"command":"seek"}),
    ] {
        assert!(parse(bad).is_err());
    }
}

#[test]
fn queued_clear_survives_a_pending_install() {
    let f = Fixture::new();
    let player = Transport::capture(Some(SESSION)).unwrap();
    let gate = player.state.range.write().unwrap();
    PLAYER.lock().unwrap().as_mut().unwrap().seeks_pending = 1;
    let clear = std::thread::spawn(|| set_range(SESSION, None, None));
    let until = Instant::now() + IPC_IO_TIMEOUT;
    while Arc::strong_count(&player.state) < 3 && !clear.is_finished() {
        assert!(Instant::now() < until);
        std::thread::yield_now();
    }
    PLAYER.lock().unwrap().as_mut().unwrap().seeks_pending = 0;
    drop(gate);
    assert!(clear.join().unwrap().is_ok());
    assert_eq!(f.peer().properties[A], "no");
    assert_eq!(f.peer().properties[B], "no");
}

#[test]
fn a_changed_entry_rejects_even_an_explicit_clear() {
    let f = Fixture::new();
    set().unwrap();
    f.peer().properties["playlist/0/id"] = json!(7);
    let writes = f.peer().writes();
    assert!(set_range(SESSION, None, None).is_err());
    assert_eq!(f.peer().writes(), writes);
}

#[test]
fn native_controls_can_turn_off_a_loop_without_the_app_rearming_it() {
    let f = Fixture::new();
    set().unwrap();
    f.peer().properties[A] = json!("no");
    f.peer().properties[B] = json!("no");
    let sample = serde_json::to_value(position(SESSION).unwrap()).unwrap();
    assert!(sample.get("startMs").is_none());
    assert!(sample.get("endMs").is_none());
    let writes = f.peer().writes().len();
    seek_relative(10.0).unwrap();
    assert_eq!(f.peer().writes().len(), writes + 1);
    assert_eq!(
        f.peer().writes().last().unwrap(),
        &json!(["seek", 10.0, "relative"])
    );
}

fn invalidate() {
    observe(
        91,
        &mut PlaybackEvents {
            phase: FilePhase::Invalid,
            ..Default::default()
        },
    );
}

#[test]
fn a_retained_first_playlist_row_does_not_own_the_playing_file() {
    let f = Fixture::new();
    set().unwrap();
    let writes = f.peer().writes();
    f.peer().properties["playlist-count"] = json!(2);
    f.peer().properties["playlist-playing-pos"] = json!(1);
    assert_eq!(f.peer().properties["playlist/0/id"], 3);
    assert!(set_range(SESSION, None, None).is_err());
    assert!(set().is_err());
    invalidate();
    assert_eq!(f.peer().writes(), writes);
}

#[test]
fn invalidation_rechecks_the_playing_row_before_cleanup() {
    let f = Fixture::new();
    set().unwrap();
    let writes = f.peer().writes();
    f.peer().properties["playlist-count"] = json!(2);
    f.peer().properties["playlist-playing-pos"] = json!(1);
    invalidate();
    assert_eq!(f.peer().writes(), writes);
}

#[test]
fn failed_cleanup_on_invalidation_retries_only_for_the_same_playing_owner() {
    let f = Fixture::new();
    set().unwrap();
    f.peer().fail = Some(json!(["get_property", "playlist/0/id"]));
    invalidate();
    assert_eq!(f.peer().properties[A], 4.125);
    assert_eq!(f.peer().properties[B], 6.125);
    f.peer().fail = None;
    invalidate();
    assert_eq!(f.peer().properties[A], "no");
    assert_eq!(f.peer().properties[B], "no");
    let after = f.peer().commands.len();
    invalidate();
    assert_eq!(f.peer().commands.len(), after);
}

#[test]
fn pending_cleanup_has_a_bounded_retry_budget_and_an_explicit_seek_can_retry() {
    let f = Fixture::new();
    set().unwrap();
    f.peer().fail = Some(json!(["get_property", "playlist/0/id"]));
    for _ in 0..8 {
        invalidate();
    }
    let after = f.peer().commands.len();
    invalidate();
    assert_eq!(f.peer().commands.len(), after);
    f.peer().fail = None;
    seek_relative(1.0).unwrap();
    assert_eq!(f.peer().properties[A], "no");
    assert_eq!(f.peer().properties[B], "no");
    assert_eq!(
        f.peer().writes().last().unwrap(),
        &json!(["seek", 1.0, "relative"])
    );
}

#[test]
fn pending_cleanup_is_retired_when_playback_moves_to_a_different_entry() {
    let f = Fixture::new();
    set().unwrap();
    let writes = f.peer().writes();
    f.peer().fail = Some(json!(["get_property", "playlist/0/id"]));
    invalidate();
    f.peer().fail = None;
    f.peer().properties["playlist-count"] = json!(2);
    f.peer().properties["playlist-playing-pos"] = json!(1);
    invalidate();
    f.peer().properties["playlist-count"] = json!(1);
    f.peer().properties["playlist-playing-pos"] = json!(0);
    invalidate();
    assert_eq!(f.peer().writes(), writes);
}

#[test]
fn each_endpoint_write_needs_the_original_playing_row() {
    let f = Fixture::new();
    set().unwrap();
    let count = f.peer().writes().len();
    f.peer().switch_row_after = Some(json!(["set_property", B, "no"]));
    invalidate();
    invalidate();
    assert_eq!(
        &f.peer().writes()[count..],
        &[json!(["set_property", B, "no"])]
    );
}

#[test]
fn a_replacement_during_setup_cannot_receive_points_or_a_seek() {
    let f = Fixture::new();
    f.peer().switch_row_after = Some(json!(["set_property", B, "no"]));
    assert!(set().is_err());
    assert_eq!(f.peer().writes(), [json!(["set_property", B, "no"])]);
}

#[test]
fn a_replacement_after_sampling_cannot_receive_a_frame_step() {
    let f = Fixture::new();
    f.peer().switch_row_after = Some(json!(["get_property", "pause"]));
    assert!(step_frame(SESSION).is_err());
    assert!(f.peer().writes().is_empty());
}

#[test]
fn scene_ranges_require_this_session_exact_duration_and_no_overlap() {
    let fixture = Fixture::new();
    let rows = |start, end| {
        serde_json::from_value::<Vec<scene::Range>>(
            json!([{"startMs":start,"endMs":end,"kind":"mute"}]),
        )
        .unwrap()
    };
    assert!(scene::set("92", 1, 100500, rows(1000, 5000)).is_err());
    assert!(scene::set(SESSION, 2, 100490, rows(1000, 5000)).is_err());
    assert!(scene::set(SESSION, 3, 100500, rows(5000, 5001)).is_err());
    assert!(scene::set(SESSION, 4, 100500, rows(5000, 100501)).is_err());
    let mut both = rows(1000, 5000);
    both.extend(rows(4000, 6000));
    assert!(scene::set(SESSION, 5, 100500, both).is_err());
    assert!(scene::set(SESSION, 6, 100500, vec![]).is_ok());
    assert!(scene::set(SESSION, 5, 100500, rows(2000, 3000)).is_err());
    assert!(fixture.peer().writes().is_empty());
}

impl Fixture {
    fn install_scenes(&self) {
        self.peer().properties["mute"] = json!(false);
        self.peer().properties["pause"] = json!(false);
        self.peer().properties[A] = json!("no");
        self.peer().properties[B] = json!("no");
        self.peer().properties["chapter-list"] = json!([]);
        let ranges = serde_json::from_value(json!([
            {"startMs":10000,"endMs":20000,"kind":"mute"},
            {"startMs":20000,"endMs":30000,"kind":"warn"},
            {"startMs":30000,"endMs":40000,"kind":"skip"}
        ]))
        .unwrap();
        scene::set(SESSION, 1, 100500, ranges).unwrap();
        self.scene_tick(7.0, false);
    }

    fn scene_event(&self, key: &str, data: Value) {
        let mut peer = self.peer();
        peer.properties[key] = data.clone();
        let (_, stream) = peer
            .watches
            .iter_mut()
            .rev()
            .find(|(k, _)| k == key)
            .unwrap();
        writeln!(
            stream,
            "{}",
            json!({"event":"property-change","name":key,"data":data})
        )
        .unwrap();
    }

    fn scene_tick(&self, seconds: f64, seek: bool) {
        if seek {
            let mut peer = self.peer();
            let (_, stream) = peer
                .watches
                .iter_mut()
                .rev()
                .find(|(k, _)| k == "time-pos")
                .unwrap();
            writeln!(stream, "{}", json!({"event":"seek"})).unwrap();
        }
        self.scene_event("time-pos", json!(seconds));
        observe(
            91,
            &mut PlaybackEvents {
                phase: FilePhase::Loaded(3),
                expected: Some(3),
                ..Default::default()
            },
        );
    }
}

#[test]
fn scene_events_release_only_borrowed_mute_and_do_not_repeat_a_warning() {
    let f = Fixture::new();
    f.install_scenes();
    f.scene_tick(12.0, false);
    assert_eq!(f.peer().properties["mute"], true);
    f.scene_tick(20.0, false);
    assert_eq!(f.peer().properties["mute"], false);
    f.scene_tick(21.0, false);
    assert_eq!(
        f.peer()
            .writes()
            .iter()
            .filter(|c| c[0] == "show-text")
            .count(),
        1
    );
    f.peer().properties["mute"] = json!(true);
    f.scene_tick(14.0, true);
    f.scene_tick(25.0, true);
    assert_eq!(f.peer().properties["mute"], true);
    f.peer().properties["mute"] = json!(false);
    f.scene_tick(10.0, true);
    f.scene_event("mute", json!(true));
    f.scene_event("mute", json!(false));
    f.scene_event("mute", json!(true));
    f.scene_tick(21.0, false);
    assert_eq!(f.peer().properties["mute"], true);
}

#[test]
fn scene_events_once_per_entry_and_no_jumps_over_repeat_seek_or_protected_chapters() {
    let f = Fixture::new();
    f.install_scenes();
    f.scene_tick(31.0, true);
    f.scene_tick(32.0, false);
    assert_eq!(f.peer().properties["time-pos"], 32.0);
    f.scene_tick(29.0, true);
    f.scene_tick(30.0, false);
    assert_eq!(f.peer().properties["time-pos"], 40.0);
    f.scene_tick(29.0, true);
    f.peer().properties[A] = json!(25.0);
    f.scene_tick(31.0, false);
    assert_eq!(f.peer().properties["time-pos"], 31.0);
    f.peer().properties[A] = json!("no");
    f.scene_tick(29.0, true);
    f.peer().properties["chapter-list"] = json!([{"time": 27, "title": "Post credits scene"}]);
    f.scene_tick(31.0, false);
    assert_eq!(f.peer().properties["time-pos"], 31.0);
}

#[test]
fn scene_events_do_not_release_a_user_mute_or_write_after_replacement_or_cancel() {
    let f = Fixture::new();
    f.install_scenes();
    f.scene_tick(11.0, false);
    assert_eq!(f.peer().properties["mute"], true);
    scene::set(SESSION, 2, 0, vec![]).unwrap();
    assert_eq!(f.peer().properties["mute"], false);
    assert!(scene::set(SESSION, 1, 100500, vec![]).is_err());
    let ranges =
        serde_json::from_value(json!([{"startMs":10000,"endMs":20000,"kind":"mute"}])).unwrap();
    scene::set(SESSION, 3, 100500, ranges).unwrap();
    f.peer().switch_row_after = Some(json!(["get_property", "pause"]));
    f.scene_tick(14.0, false);
    assert_eq!(f.peer().properties["mute"], false);
}

#[test]
fn scene_failed_mute_never_claims_a_later_viewer_mute() {
    let f = Fixture::new();
    f.install_scenes();
    f.peer().fail = Some(json!(["set_property", "mute", true]));
    f.scene_tick(12.0, false);
    f.peer().properties["mute"] = json!(true);
    f.scene_tick(22.0, false);
    assert_eq!(f.peer().properties["mute"], true);
}

#[test]
fn scene_lost_observer_cannot_claim_a_later_user_mute() {
    let f = Fixture::new();
    f.install_scenes();
    f.scene_tick(12.0, false);
    f.peer().watches.retain(|(key, _)| key != "mute");
    f.peer().properties["mute"] = json!(true);
    f.scene_tick(22.0, false);
    assert_eq!(f.peer().properties["mute"], true);
}

#[test]
fn scene_editing_another_range_preserves_a_manual_unmute() {
    let f = Fixture::new();
    f.install_scenes();
    f.scene_tick(11.0, false);
    f.scene_event("mute", json!(true));
    f.scene_event("mute", json!(false));
    let ranges = serde_json::from_value(json!([
        {"startMs":10000,"endMs":20000,"kind":"mute"},
        {"startMs":28000,"endMs":30000,"kind":"warn"}
    ]))
    .unwrap();
    scene::set(SESSION, 2, 100500, ranges).unwrap();
    f.scene_tick(12.0, false);
    assert_eq!(f.peer().properties["mute"], false);
}

#[test]
fn scene_seek_waits_for_decode_before_claiming_mute_entry() {
    let f = Fixture::new();
    f.install_scenes();
    f.peer().properties["seeking"] = json!(true);
    f.scene_tick(11.0, true);
    assert_eq!(f.peer().properties["mute"], false);
    f.peer().properties["seeking"] = json!(false);
    f.scene_tick(11.1, false);
    assert_eq!(f.peer().properties["mute"], true);
    f.scene_tick(20.1, false);
    assert_eq!(f.peer().properties["mute"], false);
}

#[test]
fn scene_seek_does_not_consume_jump_on_pre_seek_position() {
    let f = Fixture::new();
    f.install_scenes();
    f.scene_event("time-pos", json!(7.5));
    {
        let mut peer = f.peer();
        let (_, stream) = peer
            .watches
            .iter_mut()
            .rev()
            .find(|(k, _)| k == "time-pos")
            .unwrap();
        writeln!(stream, "{}", json!({"event":"seek"})).unwrap();
    }
    observe(
        91,
        &mut PlaybackEvents {
            phase: FilePhase::Loaded(3),
            expected: Some(3),
            ..Default::default()
        },
    );
    f.scene_tick(31.0, false);
    assert_eq!(f.peer().properties["time-pos"], 31.0);
    assert!(!f.peer().writes().iter().any(|c| c[0] == "seek"));
}

#[test]
fn scene_unsettled_seek_outside_a_range_does_not_arm_auto_skip() {
    let f = Fixture::new();
    f.install_scenes();
    f.peer().properties["seeking"] = json!(true);
    f.scene_tick(7.1, true);
    f.peer().properties["seeking"] = json!(false);
    f.scene_tick(32.0, false);
    f.scene_tick(32.1, false);
    assert!(!f.peer().writes().iter().any(|c| c[0] == "seek"));
    assert_eq!(
        f.peer()
            .writes()
            .iter()
            .filter(|c| c[0] == "show-text")
            .count(),
        1
    );
}

fn native_track_fixture() -> Fixture {
    let f = Fixture::new();
    f.peer().properties["track-list"] = json!([
        {"type":"video", "id":1, "selected":true},
        {"type":"audio", "id":9, "selected":true, "lang":"por", "title":"Portuguese (Brazil)", "default":true},
        {"type":"audio", "id":42, "selected":false, "lang":"jpn", "title":"Original commentary"},
        {"type":"sub", "id":9, "selected":false, "lang":"zh-Hant", "hearing-impaired":true, "title":"Private metadata"},
        {"type":"sub", "id":67, "selected":false, "external":true, "external-filename":"private file"},
        {"type":"sub", "id":68, "selected":false, "lang":"https://private.invalid/en"}
    ]);
    f.peer().properties["sub-visibility"] = json!(true);
    f
}

#[test]
fn native_track_commands_remain_typed_and_confirm_the_active_id() {
    use tracks::Kind;
    let f = native_track_fixture();
    for stale in ["", "091", "92"] {
        assert!(tracks::list(stale).is_err());
    }
    assert!(f.peer().commands.is_empty());
    let rows = tracks::list(SESSION).unwrap();
    let safe = serde_json::to_value(&rows).unwrap();
    assert_eq!(safe.as_array().unwrap().len(), 4);
    assert_eq!(safe[0]["language"], "pt-BR");
    assert_eq!(safe[1]["commentary"], true);
    assert_eq!(safe[2]["sdh"], true);
    assert_eq!(safe[3]["language"], "");
    assert!(!safe.to_string().to_lowercase().contains("private"));
    for (kind, id) in [
        (Kind::Audio, 0),
        (Kind::Sub, 42),
        (Kind::Sub, 67),
        (Kind::Audio, 1),
    ] {
        assert!(tracks::choose(SESSION, &rows, kind, id).is_err());
    }
    assert!(f.peer().writes().is_empty());
    let switched = tracks::choose(SESSION, &rows, Kind::Audio, 42).unwrap();
    assert!(tracks::choose(SESSION, &rows, Kind::Sub, 9).is_err());
    let selected = tracks::choose(SESSION, &switched, Kind::Sub, 9).unwrap();
    tracks::choose(SESSION, &selected, Kind::Sub, 0).unwrap();
    assert_eq!(
        f.peer().writes(),
        [
            json!(["set_property", "file-local-options/aid", 42]),
            json!(["set_property", "file-local-options/sid", 9]),
            json!(["set_property", "file-local-options/sid", "no"])
        ]
    );
}

#[test]
fn native_track_changes_fail_closed_for_ambiguous_replaced_or_retired_files() {
    use tracks::Kind;
    let f = native_track_fixture();
    let rows = tracks::list(SESSION).unwrap();
    f.peer().properties["track-list"][2]["id"] = json!(9);
    assert!(tracks::list(SESSION).is_err());
    f.peer().properties["track-list"][2]["id"] = json!(42);
    f.peer().properties["track-list"][2]["lang"] = json!("en");
    assert!(tracks::choose(SESSION, &rows, Kind::Audio, 42).is_err());
    f.peer().properties["track-list"][2]["lang"] = json!("jpn");
    f.peer().switch_row_after = Some(json!(["get_property", "track-list"]));
    assert!(tracks::choose(SESSION, &rows, Kind::Audio, 42).is_err());
    assert!(f.peer().writes().is_empty());
    f.peer().properties["playlist-count"] = json!(1);
    f.peer().properties["playlist-playing-pos"] = json!(0);
    f.peer().switch_row_after = None;
    f.peer().revoke_on = Some(json!(["get_property", "track-list"]));
    assert!(tracks::choose(SESSION, &rows, Kind::Audio, 42).is_err());
    assert!(f.peer().writes().is_empty());
}

#[test]
fn native_track_selection_never_claims_an_unconfirmed_switch_or_hidden_captions() {
    let f = native_track_fixture();
    let rows = tracks::list(SESSION).unwrap();
    f.peer().skip_track = true;
    assert!(tracks::choose(SESSION, &rows, tracks::Kind::Sub, 9).is_err());
    f.peer().skip_track = false;
    f.peer().properties["sub-visibility"] = json!(false);
    assert!(tracks::choose(SESSION, &rows, tracks::Kind::Sub, 9).is_err());
}

#[test]
fn native_track_projection_discards_private_identifiers_and_invalid_external_flags() {
    let f = native_track_fixture();
    f.peer().properties["track-list"][5]["lang"] = json!("en-private-id");
    let rows = tracks::list(SESSION).unwrap();
    let safe = serde_json::to_value(rows).unwrap();
    assert_eq!(safe[3]["language"], "");
    f.peer().properties["track-list"][2]["external"] = json!("true");
    assert!(tracks::list(SESSION).is_err());
    assert!(f.peer().writes().is_empty());
}

#[test]
fn native_track_titles_respect_negated_accessibility_labels_and_explicit_flags() {
    let f = native_track_fixture();
    for label in [
        "non-SDH",
        "Not hearing impaired",
        "CC off",
        "No CC",
        "SDH-free",
    ] {
        f.peer().properties["track-list"][5]["title"] = json!(label);
        f.peer().properties["track-list"][3]["title"] = json!(label);
        let safe = serde_json::to_value(tracks::list(SESSION).unwrap()).unwrap();
        assert_eq!(safe[3]["sdh"], false, "{label}");
        assert_eq!(safe[2]["sdh"], true, "{label}");
    }
}

#[test]
fn native_track_projection_refines_only_consistent_constrained_labels() {
    let f = native_track_fixture();
    for (tag, title, expected) in [
        ("fre", "French (Canada) [SDH]", "fr-CA"),
        ("chi", "Traditional Chinese", "zh-Hant"),
        ("srp", "Serbian (Latin)", "sr-Latn"),
        ("Portuguese", "Portuguese (Portugal)", "pt-PT"),
        ("eng", "English (Australia)", "en-AU"),
        ("en-GB", "American English", "en-GB"),
        ("fr", "Portuguese (Brazil)", "fr"),
        ("por", "Private Release Portuguese (Brazil)", "por"),
    ] {
        f.peer().properties["track-list"][5]["lang"] = json!(tag);
        f.peer().properties["track-list"][5]["title"] = json!(title);
        let safe = serde_json::to_value(tracks::list(SESSION).unwrap()).unwrap();
        assert_eq!(safe[3]["language"], expected, "{title}");
    }
}

#[test]
fn sound_edits_are_bound_to_the_file_and_leave_native_controls_and_device_volume_alone() {
    let f = Fixture::new();
    f.peer().properties["volume"] = json!(22.0);
    f.peer().properties["replaygain-fallback"] = json!(0.0);
    let night = sound::Policy::new(85, true, 0).unwrap();
    assert!(set_sound("92", night).is_err());
    assert!(set_sound(SESSION, sound::Policy::new(85, true, 4).unwrap()).is_err());
    assert!(f.peer().commands.is_empty());
    set_sound(SESSION, night).unwrap();
    assert_eq!(f.peer().properties["replaygain-fallback"], -6.021);
    assert_eq!(f.peer().properties["volume"], 22.0);
    f.peer().properties["volume"] = json!(100.0);
    assert_eq!(f.peer().properties["replaygain-fallback"], -6.021);
    set_sound(SESSION, sound::Policy::default()).unwrap();
    assert_eq!(f.peer().properties["replaygain-fallback"], 0.0);
    assert_eq!(
        f.peer().writes(),
        vec![
            json!(["set_property", "replaygain-fallback", -6.021]),
            json!(["set_property", "replaygain-fallback", 0.0])
        ]
    );
    f.peer().change_owner_on = Some(json!(["get_property", "playlist-count"]));
    assert!(set_sound(SESSION, night).is_err());
    assert_eq!(f.peer().properties["replaygain-fallback"], 0.0);
}

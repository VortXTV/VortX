/// Older web clients expect a bare string. A negotiated reply advertises only
/// the typed commands required for one local torrent file, never a general player.
pub(crate) fn reply(
    contract: Option<u8>,
    base: &str,
    available: bool,
) -> Result<serde_json::Value, String> {
    match contract {
        None => Ok(serde_json::json!(base)),
        Some(1) if available => Ok(serde_json::json!({
            "contract": 1,
            "base": base,
            "sound": 1,
            "methods": [
                "mpv_play", "mpv_stop", "mpv_set_paused", "mpv_seek_relative", "mpv_status",
                "mpv_set_replay_range", "mpv_step_frame", "mpv_replay_position", "mpv_set_scene_ranges",
                "mpv_tracks", "mpv_choose_track"
            ]
        })),
        Some(1) => Err("native playback is unavailable".into()),
        Some(_) => Err("unsupported playback contract".into()),
    }
}

/// The same parked player must own both IPC samples. A later source cannot
/// inherit progress even if it starts before the duration reply arrives.
pub(crate) fn position(
    read: impl Fn(&str) -> Option<f64>,
    current: impl FnOnce() -> bool,
) -> Option<(u64, u64)> {
    let time = read("time-pos")?;
    let duration = read("duration")?;
    if !time.is_finite()
        || !duration.is_finite()
        || time < 0.0
        || duration < 0.001
        || time > duration
        || !current()
    {
        return None;
    }
    Some(((time * 1000.0) as u64, (duration * 1000.0) as u64))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_changed_player_or_inconsistent_sample_cannot_report_progress() {
        let sample = |key: &str| Some(if key == "time-pos" { 1.25 } else { 54.5 });
        assert_eq!(position(sample, || true), Some((1_250, 54_500)));
        assert_eq!(position(sample, || false), None);
        assert_eq!(position(|_| None, || true), None);
        assert_eq!(position(|_| Some(f64::NAN), || true), None);
        assert_eq!(position(|_| Some(-1.0), || true), None);
        assert_eq!(position(|_| Some(0.0), || true), None);
    }

    #[test]
    fn old_clients_keep_the_string_but_new_clients_need_the_current_contract() {
        let base = "http://127.0.0.1:8342";
        assert_eq!(reply(None, base, true).unwrap(), base);
        assert_eq!(reply(None, base, false).unwrap(), base);
        assert!(reply(Some(2), base, true).is_err());
        assert!(reply(Some(0), base, true).is_err());
        let capable = reply(Some(1), base, true).unwrap();
        assert_eq!(capable["contract"], 1);
        assert_eq!(capable["base"], base);
        assert_eq!(capable["sound"], 1);
        assert_eq!(
            capable["methods"],
            serde_json::json!([
                "mpv_play",
                "mpv_stop",
                "mpv_set_paused",
                "mpv_seek_relative",
                "mpv_status",
                "mpv_set_replay_range",
                "mpv_step_frame",
                "mpv_replay_position",
                "mpv_set_scene_ranges",
                "mpv_tracks",
                "mpv_choose_track"
            ])
        );
        assert!(reply(Some(1), base, false).is_err());
    }

    #[test]
    fn replay_permissions_are_only_for_the_existing_main_window_and_origin() {
        let capability: serde_json::Value =
            serde_json::from_str(include_str!("../capabilities/default.json")).unwrap();
        assert_eq!(capability["windows"], serde_json::json!(["main"]));
        assert_eq!(
            capability["remote"],
            serde_json::json!({"urls":["https://web.vortx.tv/*"]})
        );
        assert!(capability.get("webviews").is_none());
        let expected = [
            "server_status",
            "server_base_url",
            "mpv_play",
            "mpv_set_paused",
            "mpv_seek_relative",
            "mpv_stop",
            "mpv_status",
            "mpv_set_replay_range",
            "mpv_step_frame",
            "mpv_replay_position",
            "mpv_set_scene_ranges",
            "mpv_tracks",
            "mpv_choose_track",
        ];
        let mut permissions = vec!["core:default".to_owned()];
        permissions.extend(expected.map(|name| format!("allow-{}", name.replace('_', "-"))));
        assert_eq!(capability["permissions"], serde_json::json!(permissions));
        let declared: Vec<_> = include_str!("../build.rs")
            .lines()
            .filter_map(|line| {
                line.trim()
                    .strip_prefix('"')?
                    .strip_suffix(',')?
                    .strip_suffix('"')
            })
            .collect();
        assert_eq!(declared, expected);
    }
}

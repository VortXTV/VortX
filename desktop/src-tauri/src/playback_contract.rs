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
            "methods": ["mpv_play", "mpv_stop", "mpv_set_paused", "mpv_seek_relative", "mpv_status"]
        })),
        Some(1) => Err("native playback is unavailable".into()),
        Some(_) => Err("unsupported playback contract".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        assert_eq!(
            capable["methods"],
            serde_json::json!([
                "mpv_play",
                "mpv_stop",
                "mpv_set_paused",
                "mpv_seek_relative",
                "mpv_status"
            ])
        );
        assert!(reply(Some(1), base, false).is_err());
    }
}

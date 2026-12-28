/// Only fixed format names can cross the shell boundary. A title or extension is never evidence.
pub(crate) fn subtitle_format(codec: &str) -> Option<&'static str> {
    Some(match codec {
        "hdmv_pgs_subtitle" | "pgssub" => "PGS",
        "dvd_subtitle" | "dvdsub" => "VobSub",
        "dvb_subtitle" | "dvbsub" => "DVB",
        "xsub" => "XSUB",
        "subrip" | "srt" => "SRT",
        "ass" => "ASS",
        "ssa" => "SSA",
        "webvtt" => "WebVTT",
        "mov_text" => "TX3G",
        "ttml" => "TTML",
        "text" => "Plain text",
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::subtitle_format;

    #[test]
    fn only_recognised_subtitle_formats_leave_the_track_inventory() {
        for (raw, expected) in [
            ("hdmv_pgs_subtitle", "PGS"),
            ("dvd_subtitle", "VobSub"),
            ("dvb_subtitle", "DVB"),
            ("subrip", "SRT"),
            ("ass", "ASS"),
            ("webvtt", "WebVTT"),
            ("mov_text", "TX3G"),
        ] {
            assert_eq!(subtitle_format(raw), Some(expected));
        }
        for raw in [
            "",
            "private.ass",
            "https://private.invalid/pgs",
            "ass\n",
            "subrip?token",
            "../dvd_subtitle",
            "malformed",
        ] {
            assert_eq!(subtitle_format(raw), None);
        }
    }
}

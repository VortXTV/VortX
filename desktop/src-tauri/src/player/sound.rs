//! Per-file software volume. Never select a device, switch exclusive mode,
//! change the system mixer, or infer receiver support from a requested codec.
// A DTS-HD stream may expose a DTS core. Treat both as a single receiver choice.
const CODECS: [&str; 4] = ["ac3", "eac3", "dts,dts-hd", "truehd"];
const INVALID: &str = "invalid player sound settings";

#[derive(Clone, Copy, Debug)]
pub(crate) struct Policy {
    ceiling: u8,
    night: bool,
    codecs: u8,
}

impl Default for Policy {
    fn default() -> Self {
        Self {
            ceiling: 100,
            night: false,
            codecs: 0,
        }
    }
}

impl Policy {
    pub(crate) fn new(ceiling: u8, night: bool, codecs: u8) -> Result<Self, String> {
        if !(5..=100).contains(&ceiling)
            || !ceiling.is_multiple_of(5)
            || codecs >= 1 << CODECS.len()
        {
            return Err(INVALID.into());
        }
        Ok(Self {
            ceiling,
            night,
            codecs,
        })
    }

    pub(crate) fn limit(self) -> u8 {
        if self.night {
            self.ceiling.min(50)
        } else {
            self.ceiling
        }
    }

    pub(crate) fn same_receiver(self, other: Self) -> bool {
        self.codecs == other.codecs
    }

    // The user's native volume keys and OSC still span 0..100. Bound their
    // full range before any sample plays, including during IPC delays. Round
    // attenuation down so even the decimal option cannot overshoot the cap.
    pub(crate) fn gain_db(self) -> f64 {
        (20_000.0 * (f64::from(self.limit()) / 100.0).log10()).floor() / 1000.0
    }

    pub(crate) fn args(self) -> Vec<String> {
        self.args_for(cfg!(target_os = "macos"))
    }

    fn args_for(self, macos: bool) -> Vec<String> {
        // With tag-based ReplayGain disabled the fallback is unconditional.
        // Both packaged mixers support it, including the older Linux build.
        let mut args = vec![
            "--volume-max=100".to_owned(),
            "--replaygain=no".to_owned(),
            format!("--replaygain-fallback={:.3}", self.gain_db()),
        ];
        // Preserve ordinary native controls without exposing a command prompt
        // that can override the cap. The prompt changed names after mpv 0.37.
        if macos {
            args.push("--volume-gain-max=0".to_owned());
            args.push("--load-commands=no".to_owned());
        } else {
            args.push("--load-osd-console=no".to_owned());
        }
        if self.codecs != 0 {
            let requested = CODECS
                .iter()
                .enumerate()
                .filter_map(|(i, &name)| (self.codecs & (1 << i) != 0).then_some(name))
                .collect::<Vec<_>>()
                .join(",");
            args.push(format!("--audio-spdif={requested}"));
        }
        args
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_gain_is_bounded_even_at_full_keyboard_or_osc_volume() {
        let normal = Policy::default();
        assert_eq!(normal.limit(), 100);
        assert_eq!(normal.args(), normal.args_for(cfg!(target_os = "macos")));
        let linux = normal.args_for(false);
        assert_eq!(
            linux,
            [
                "--volume-max=100",
                "--replaygain=no",
                "--replaygain-fallback=0.000",
                "--load-osd-console=no"
            ]
        );
        assert_eq!(
            normal.args_for(true),
            [
                "--volume-max=100",
                "--replaygain=no",
                "--replaygain-fallback=0.000",
                "--volume-gain-max=0",
                "--load-commands=no"
            ]
        );
        for n in [0, 1, 6, 99, 101, 255] {
            assert!(Policy::new(n, false, 0).is_err());
        }
        for n in (5..=100).step_by(5) {
            for night in [true, false] {
                let policy = Policy::new(n, night, 0).unwrap();
                let expected = f64::from(if night { n.min(50) } else { n }) / 100.0;
                let args = policy.args_for(false);
                assert_eq!(&args[0..3], &policy.args_for(true)[0..3]);
                assert_eq!(args[0], "--volume-max=100");
                assert_eq!(args[1], "--replaygain=no");
                let db: f64 = args[2]
                    .strip_prefix("--replaygain-fallback=")
                    .unwrap()
                    .parse()
                    .unwrap();
                let actual = 10_f64.powf(db / 20.0);
                assert!(actual <= expected && expected - actual < 0.0002);
            }
        }
    }

    #[test]
    fn only_explicit_families_are_requested_and_dts_always_includes_the_core() {
        for bits in [16, 17, 32, 255] {
            assert!(Policy::new(100, false, bits).is_err());
        }
        for (i, name) in ["ac3", "eac3", "dts,dts-hd", "truehd"]
            .into_iter()
            .enumerate()
        {
            let wanted = Policy::new(30, true, 1 << i).unwrap();
            assert!(wanted.same_receiver(Policy::new(85, false, 1 << i).unwrap()));
            assert!(!wanted.same_receiver(Policy::default()));
            assert_eq!(
                wanted.args().last().unwrap(),
                &format!("--audio-spdif={name}")
            );
        }
        assert_eq!(
            Policy::new(85, false, 15).unwrap().args().last().unwrap(),
            "--audio-spdif=ac3,eac3,dts,dts-hd,truehd"
        );
    }
}

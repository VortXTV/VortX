// A page may announce an eligible load, but never request a level change. Only
// the native menu sends Click. A lost renderer must release even a paused film.
use std::time::{Duration, Instant};
use Action::*;

pub(crate) trait Window {
    fn eligible(&self, native: u64) -> bool;
    fn top(&self) -> Option<bool>;
    fn set_top(&self, value: bool) -> bool;
}

const TTL: Duration = Duration::from_secs(6);
pub(crate) enum Action {
    Signal([u64; 3]), // ordered notification, local load, embedded session (zero for HTML)
    Click,
    Check,
    Reload,
    Stop,
}

#[derive(Default)]
pub(crate) struct Policy {
    sequence: u64,
    owner: Option<(u64, u64)>,
    last: Option<Instant>,
    saved: Option<bool>,
}

impl Policy {
    // Return enabled and checked for the native item. Keep the original level
    // until the window confirms that the restore command was accepted.
    pub(crate) fn update(
        &mut self,
        action: Action,
        now: Instant,
        window: &impl Window,
    ) -> (bool, bool) {
        let previous = self.owner;
        let expired = self
            .last
            .is_some_and(|then| now.duration_since(then) >= TTL);
        if expired {
            self.owner = None;
        }
        match action {
            Signal([sequence, load, native]) if sequence > self.sequence => {
                self.sequence = sequence;
                self.last = Some(now);
                self.owner = (load != 0).then_some((load, native));
            }
            Reload => {
                self.owner = None;
                self.sequence = 0;
            }
            Stop => self.owner = None,
            _ => {}
        }
        if let Some((_, native)) = self.owner {
            if !window.eligible(native) {
                self.owner = None;
            }
        }
        let clicked = matches!(action, Click);
        if let Some(before) = self.saved {
            // Never raise a window on cleanup. Another host action can also
            // release the level while this menu is still checked.
            if window.top() == Some(false) {
                self.saved = None;
            } else if expired || previous != self.owner || self.owner.is_none() || clicked {
                if before || window.set_top(false) {
                    self.saved = None;
                } else {
                    self.owner = None;
                }
            }
        } else if clicked && self.owner.is_some() {
            if let Some(before) = window.top() {
                if before || window.set_top(true) {
                    self.saved = Some(before);
                }
            }
        }
        (self.owner.is_some(), self.saved.is_some())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};

    #[derive(Default)]
    struct Surface {
        top: Cell<bool>,
        route: Cell<bool>,
        video: Cell<u64>,
        failed: Cell<bool>,
        writes: RefCell<Vec<bool>>,
    }

    impl Window for Surface {
        fn eligible(&self, native: u64) -> bool {
            self.route.get() && self.video.get() == native
        }
        fn top(&self) -> Option<bool> {
            Some(self.top.get())
        }
        fn set_top(&self, value: bool) -> bool {
            self.writes.borrow_mut().push(value);
            if self.failed.get() {
                return false;
            }
            self.top.set(value);
            true
        }
    }

    fn setup() -> (Policy, Surface, Instant) {
        let window = Surface::default();
        window.route.set(true);
        (Policy::default(), window, Instant::now())
    }

    #[test]
    fn changing_the_level_outside_the_player_revokes_it_without_another_write() {
        for original in [true, false] {
            for route in [true, false] {
                let (mut p, w, t) = setup();
                w.top.set(original);
                p.update(Signal([1, 12, 0]), t, &w);
                p.update(Click, t, &w);
                w.writes.borrow_mut().clear();
                w.top.set(false);
                w.route.set(route);
                assert_eq!(p.update(Check, t, &w), (route, false));
                assert!(w.writes.borrow().is_empty());
                assert!(!w.top.get());
            }
        }
    }

    #[test]
    fn only_a_native_click_changes_level_and_preserves_the_original_level() {
        for before in [true, false] {
            let (mut p, w, t) = setup();
            w.top.set(before);
            assert_eq!(p.update(Click, t, &w), (false, false));
            assert_eq!(p.update(Signal([1, 12, 0]), t, &w), (true, false));
            assert!(w.writes.borrow().is_empty());
            assert_eq!(p.update(Click, t, &w), (true, true));
            assert!(w.top.get());
            assert_eq!(p.update(Signal([2, 12, 0]), t, &w), (true, true));
            assert_eq!(p.update(Click, t, &w), (true, false));
            assert_eq!(w.top.get(), before);
        }
    }

    #[test]
    fn a_different_load_or_engine_never_inherits_and_late_events_cannot_reenable() {
        let (mut p, w, t) = setup();
        p.update(Signal([1, 9, 0]), t, &w);
        p.update(Click, t, &w);
        assert_eq!(p.update(Signal([3, 10, 0]), t, &w), (true, false));
        assert!(!w.top.get());
        assert_eq!(p.update(Signal([2, 9, 0]), t, &w), (true, false));
        p.update(Click, t, &w);
        w.video.set(8);
        assert_eq!(p.update(Signal([4, 10, 8]), t, &w), (true, false));
        assert!(!w.top.get());
        p.update(Click, t, &w);
        assert_eq!(p.update(Signal([5, 0, 0]), t, &w), (false, false));
        assert_eq!(p.update(Signal([4, 10, 8]), t, &w), (false, false));
        assert!(!w.top.get());
    }

    #[test]
    fn route_loss_missing_embedded_video_renderer_timeout_or_reload_restores() {
        for cause in 0..5 {
            let (mut p, w, t) = setup();
            w.video.set(3);
            assert_eq!(p.update(Signal([1, 11, 2]), t, &w), (false, false));
            p.update(Signal([2, 11, 3]), t, &w);
            p.update(Click, t, &w);
            assert!(w.top.get());
            if cause == 0 {
                w.route.set(false);
            }
            if cause == 1 {
                w.video.set(0);
            }
            let later = if cause == 2 { t + TTL } else { t };
            assert_eq!(
                p.update(
                    if cause == 3 {
                        Reload
                    } else if cause == 4 {
                        Stop
                    } else {
                        Check
                    },
                    later,
                    &w
                ),
                (false, false)
            );
            assert!(!w.top.get());
            if cause == 3 {
                assert_eq!(p.update(Signal([1, 11, 3]), t, &w), (true, false));
            }
        }
    }

    #[test]
    fn failed_enable_never_claims_success_and_failed_restore_is_retried() {
        let (mut p, w, t) = setup();
        p.update(Signal([1, 9, 0]), t, &w);
        w.failed.set(true);
        assert_eq!(p.update(Click, t, &w), (true, false));
        w.failed.set(false);
        assert_eq!(p.update(Click, t, &w), (true, true));
        w.failed.set(true);
        p.update(Signal([2, 0, 0]), t, &w);
        assert!(w.top.get());
        w.failed.set(false);
        assert_eq!(p.update(Check, t, &w), (false, false));
        assert!(!w.top.get());
    }
}

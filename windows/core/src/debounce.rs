//! When a call starts, goes quiet, comes back and ends: the debounce of call detection as a pure
//! state machine, ported one to one from the Mac (`Sources/RecorderLogic/CallDebouncer.swift`). The
//! detector feeds it one poll at a time (which sources are in a call right now, and when); no timers
//! inside, so the tests drive it with a made-up clock.
//!
//! Why "quiet" exists: a call app lets go of the microphone or the speakers for a few seconds now and
//! then (reconnect, switching huddles, a ringtone ending). A quiet call is not over until it stays
//! quiet for `stop_grace`; meanwhile the recorder keeps the audio in memory and either writes it on
//! (`Resumed`) or drops it (`Ended`), so the file has neither a gap nor a dead tail.

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Started { source_id: String },
    /// The call's own source stopped; it may come back within `stop_grace`.
    Quiet,
    /// It came back in time: the same call goes on.
    Resumed,
    /// Quiet for `stop_grace`, or another source took over while it was quiet.
    Ended,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Source {
    pub id: String,
    pub is_browser: bool,
}

#[derive(Debug, Clone)]
pub struct CallDebouncer {
    /// Consecutive active polls before a call counts as started. Native apps are a strong signal;
    /// browsers can briefly show input + output from dictation over music, so they wait longer.
    pub app_start_streak: u32,
    pub browser_start_streak: u32,
    /// Seconds a call may stay quiet and still be the same call (the longest gap seen between two
    /// files of one call on the Mac was 19 s).
    pub stop_grace: f64,
    in_call: bool,
    source_id: Option<String>,
    quiet_since: Option<f64>,
    streak: u32,
}

impl Default for CallDebouncer {
    fn default() -> Self {
        Self {
            app_start_streak: 2,
            browser_start_streak: 4,
            stop_grace: 30.0,
            in_call: false,
            source_id: None,
            quiet_since: None,
            streak: 0,
        }
    }
}

impl CallDebouncer {
    pub fn in_call(&self) -> bool {
        self.in_call
    }

    pub fn source_id(&self) -> Option<&str> {
        self.source_id.as_deref()
    }

    pub fn quiet_since(&self) -> Option<f64> {
        self.quiet_since
    }

    /// One poll: `active` = sources in a call right now, in priority order. Returns what changed.
    pub fn poll(&mut self, now: f64, active: &[Source]) -> Vec<Event> {
        let mut events = Vec::new();
        if self.in_call {
            let own_active = self
                .source_id
                .as_deref()
                .is_some_and(|id| active.iter().any(|s| s.id == id));
            if own_active {
                if self.quiet_since.take().is_some() {
                    events.push(Event::Resumed);
                }
                return events;
            }
            // The call's own source is not active.
            if self.quiet_since.is_none() {
                self.quiet_since = Some(now);
                self.streak = 0;
                events.push(Event::Quiet);
            }
            if !active.is_empty() {
                // Another source is in a call while ours is quiet: once it has its start streak,
                // that is a new call, not this one coming back.
                self.streak += 1;
                if self.streak >= self.required_streak(active) {
                    self.end(&mut events);
                    self.start(&active[0], &mut events);
                }
                return events;
            }
            self.streak = 0;
            if let Some(since) = self.quiet_since {
                if now - since >= self.stop_grace {
                    self.end(&mut events);
                }
            }
            return events;
        }
        let Some(primary) = active.first() else {
            self.streak = 0;
            return events;
        };
        self.streak += 1;
        if self.streak >= self.required_streak(active) {
            self.start(primary, &mut events);
        }
        events
    }

    /// Smallest streak among the active sources: an active native app does not wait on a browser's
    /// longer one.
    fn required_streak(&self, active: &[Source]) -> u32 {
        active
            .iter()
            .map(|s| if s.is_browser { self.browser_start_streak } else { self.app_start_streak })
            .min()
            .unwrap_or(self.app_start_streak)
    }

    fn start(&mut self, source: &Source, events: &mut Vec<Event>) {
        self.in_call = true;
        self.source_id = Some(source.id.clone());
        self.quiet_since = None;
        self.streak = 0;
        events.push(Event::Started { source_id: source.id.clone() });
    }

    fn end(&mut self, events: &mut Vec<Event>) {
        self.in_call = false;
        self.source_id = None;
        self.quiet_since = None;
        self.streak = 0;
        events.push(Event::Ended);
    }
}

/// The cases of the Mac's `call-debounce-test`, one for one: both apps must cut calls the same way.
#[cfg(test)]
mod tests {
    use super::*;

    const POLL: f64 = 1.5;

    fn src(id: &str, is_browser: bool) -> Source {
        Source { id: id.into(), is_browser }
    }
    fn slack() -> Source {
        src("slack", false)
    }
    fn zoom() -> Source {
        src("zoom", false)
    }
    fn chrome() -> Source {
        src("chrome", true)
    }
    fn started(id: &str) -> Event {
        Event::Started { source_id: id.into() }
    }

    /// Runs `active(t)` for `seconds` and returns (time, event) pairs.
    fn run(seconds: f64, active: impl Fn(f64) -> Vec<Source>) -> Vec<(f64, Event)> {
        let mut d = CallDebouncer::default();
        let mut out = Vec::new();
        let mut t = 0.0;
        while t <= seconds {
            for e in d.poll(t, &active(t)) {
                out.push((t, e));
            }
            t += POLL;
        }
        out
    }

    fn events(r: &[(f64, Event)]) -> Vec<Event> {
        r.iter().map(|(_, e)| e.clone()).collect()
    }

    #[test]
    fn starts_after_the_apps_two_poll_streak_and_ends_30_s_after_going_quiet() {
        let r = run(120.0, |t| if t < 60.0 { vec![slack()] } else { vec![] });
        assert_eq!(events(&r), vec![started("slack"), Event::Quiet, Event::Ended]);
        assert_eq!(r[0].0, 1.5);
        let grace = r[2].0 - r[1].0;
        assert!((30.0..31.5).contains(&grace), "grace {grace}");
    }

    #[test]
    fn a_blip_shorter_than_the_grace_keeps_one_call() {
        // 19 s gap: the longest seen between two files of one call.
        let r = run(150.0, |t| if t < 40.0 || (59.0..100.0).contains(&t) { vec![slack()] } else { vec![] });
        assert_eq!(
            events(&r),
            vec![started("slack"), Event::Quiet, Event::Resumed, Event::Quiet, Event::Ended]
        );
    }

    #[test]
    fn a_gap_longer_than_the_grace_is_two_calls() {
        let r = run(200.0, |t| if t < 30.0 || (75.0..120.0).contains(&t) { vec![slack()] } else { vec![] });
        assert_eq!(
            events(&r),
            vec![started("slack"), Event::Quiet, Event::Ended, started("slack"), Event::Quiet, Event::Ended]
        );
    }

    #[test]
    fn another_app_taking_over_while_quiet_ends_this_call_and_starts_that_one_at_once() {
        let r = run(120.0, |t| {
            if t < 30.0 {
                vec![slack()]
            } else if (33.0..70.0).contains(&t) {
                vec![zoom()]
            } else {
                vec![]
            }
        });
        assert_eq!(
            events(&r),
            vec![started("slack"), Event::Quiet, Event::Ended, started("zoom"), Event::Quiet, Event::Ended]
        );
        let zoom_at = r.iter().find(|(_, e)| *e == started("zoom")).map(|(t, _)| *t).unwrap();
        assert!(zoom_at < 37.0, "zoom started at {zoom_at}, should not wait for slack's grace");
    }

    #[test]
    fn a_browser_needs_four_polls_and_a_short_flicker_never_starts_a_call() {
        let r = run(60.0, |t| if (10.0..13.0).contains(&t) { vec![chrome()] } else { vec![] });
        assert!(events(&r).is_empty(), "flicker gave {:?}", events(&r));
        let r2 = run(60.0, |t| if t < 30.0 { vec![chrome()] } else { vec![] });
        assert_eq!(r2[0].0, 4.5);
    }

    #[test]
    fn a_second_source_active_alongside_the_calls_own_changes_nothing() {
        let r = run(100.0, |t| {
            if t >= 50.0 {
                vec![]
            } else if t > 20.0 {
                vec![slack(), chrome()]
            } else {
                vec![slack()]
            }
        });
        assert_eq!(events(&r), vec![started("slack"), Event::Quiet, Event::Ended]);
    }

    #[test]
    fn the_calls_source_coming_back_while_another_flickers_resumes_not_restarts() {
        let r = run(120.0, |t| {
            if t < 30.0 {
                vec![slack()]
            } else if t < 33.0 {
                vec![chrome()] // a browser flicker during the quiet stretch
            } else if t < 40.0 {
                vec![]
            } else if t < 70.0 {
                vec![slack()]
            } else {
                vec![]
            }
        });
        assert_eq!(
            events(&r),
            vec![started("slack"), Event::Quiet, Event::Resumed, Event::Quiet, Event::Ended]
        );
    }
}

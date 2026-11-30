//! Which apps a call can come from, and which of them are in a call right now — the Windows side of
//! the Mac's `MeetingSources` (same ids, names and priority) and of its detection rule: a source is in
//! a call when its process family holds an active audio input AND an active audio output at once.
//!
//! On Windows a family is told by executable names, not bundle ids. Audio often runs in a child
//! process (a browser's audio service, the WebView2 of new Teams), so a process belongs to the first
//! source found walking up from it through its parents. That also keeps a WebView2 that belongs to
//! some other app (Typed Up's own window included) from passing for Edge.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    App,
    Browser,
}

#[derive(Debug, PartialEq, Eq)]
pub struct MeetingSource {
    /// Stable key, the same as on the Mac ("slack", "zoom", …): folder rules and logs use it.
    pub id: &'static str,
    /// Shown in the status, e.g. "Zoom".
    pub name: &'static str,
    /// Executable names, lower case.
    pub exe_names: &'static [&'static str],
    pub kind: Kind,
}

/// The registry. Order = priority when several are active at once (the first names the status).
/// Executable names are to be confirmed on live calls (PRD/plans/windows.md, risks), as the Mac's
/// bundle ids were.
pub static ALL: &[MeetingSource] = &[
    // ── Native call apps ────────────────────────────────────────────────────────────────────────
    MeetingSource { id: "slack", name: "Slack", exe_names: &["slack.exe"], kind: Kind::App },
    MeetingSource { id: "zoom", name: "Zoom", exe_names: &["zoom.exe"], kind: Kind::App },
    // New Teams (ms-teams.exe, its WebView2 children) and the classic one.
    MeetingSource { id: "teams", name: "Microsoft Teams", exe_names: &["ms-teams.exe", "teams.exe"], kind: Kind::App },
    MeetingSource {
        id: "webex",
        name: "Webex",
        exe_names: &["ciscocollabhost.exe", "webexmta.exe", "atmgr.exe"],
        kind: Kind::App,
    },
    MeetingSource { id: "discord", name: "Discord", exe_names: &["discord.exe"], kind: Kind::App },
    MeetingSource { id: "telegram", name: "Telegram", exe_names: &["telegram.exe"], kind: Kind::App },
    // ── Browsers (Google Meet, Zoom Web, Teams Web, any WebRTC tab) ────────────────────────────
    MeetingSource { id: "chrome", name: "Chrome", exe_names: &["chrome.exe"], kind: Kind::Browser },
    MeetingSource { id: "edge", name: "Edge", exe_names: &["msedge.exe"], kind: Kind::Browser },
    MeetingSource { id: "brave", name: "Brave", exe_names: &["brave.exe"], kind: Kind::Browser },
    MeetingSource { id: "arc", name: "Arc", exe_names: &["arc.exe"], kind: Kind::Browser },
    MeetingSource { id: "opera", name: "Opera", exe_names: &["opera.exe"], kind: Kind::Browser },
    MeetingSource { id: "vivaldi", name: "Vivaldi", exe_names: &["vivaldi.exe"], kind: Kind::Browser },
    // shortcut: Yandex Browser's executable is plainly "browser.exe"; if another app is found
    // with that name on a live machine, tell them apart by the install path.
    MeetingSource { id: "yandex", name: "Yandex", exe_names: &["browser.exe"], kind: Kind::Browser },
    MeetingSource { id: "firefox", name: "Firefox", exe_names: &["firefox.exe"], kind: Kind::Browser },
];

/// The source a process belongs to: `chain` is its executable name first, then its parent's, and so
/// on up. The nearest match wins.
pub fn source_for_chain<S: AsRef<str>>(chain: &[S]) -> Option<&'static MeetingSource> {
    chain.iter().find_map(|exe| {
        let exe = exe.as_ref().to_ascii_lowercase();
        ALL.iter().find(|s| s.exe_names.contains(&exe.as_str()))
    })
}

/// One process using audio right now: its chain of executable names (see `source_for_chain`), and
/// whether it has an active input (capture) and/or output (render) session.
#[derive(Debug, Clone)]
pub struct AudioUse {
    pub chain: Vec<String>,
    pub input: bool,
    pub output: bool,
}

/// Sources in a call right now, in priority order: those whose family has both an active input and
/// an active output — not necessarily in the same process. `enabled` is the Settings switches.
pub fn active_sources(
    uses: &[AudioUse],
    enabled: impl Fn(&MeetingSource) -> bool,
) -> Vec<&'static MeetingSource> {
    ALL.iter()
        .filter(|source| enabled(source))
        .filter(|source| {
            let family = || uses.iter().filter(|u| source_for_chain(&u.chain) == Some(*source));
            family().any(|u| u.input) && family().any(|u| u.output)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn using(chain: &[&str], input: bool, output: bool) -> AudioUse {
        AudioUse { chain: chain.iter().map(|s| s.to_string()).collect(), input, output }
    }
    fn ids(sources: &[&MeetingSource]) -> Vec<&'static str> {
        sources.iter().map(|s| s.id).collect()
    }
    fn all(_: &MeetingSource) -> bool {
        true
    }

    #[test]
    fn the_registry_keeps_the_macs_ids_and_order_without_safari() {
        let mac = [
            "slack", "zoom", "teams", "webex", "discord", "telegram", "chrome", "edge", "brave", "arc", "opera",
            "vivaldi", "yandex", "firefox",
        ];
        assert_eq!(ALL.iter().map(|s| s.id).collect::<Vec<_>>(), mac);
    }

    #[test]
    fn a_child_process_belongs_to_the_nearest_source_up_its_chain() {
        // New Teams: audio in a WebView2 under ms-teams.exe — Teams, not Edge.
        let teams = source_for_chain(&["msedgewebview2.exe", "ms-teams.exe", "explorer.exe"]);
        assert_eq!(teams.map(|s| s.id), Some("teams"));
        // Chrome's audio service is chrome.exe itself.
        assert_eq!(source_for_chain(&["Chrome.EXE", "chrome.exe"]).map(|s| s.id), Some("chrome"));
        // A WebView2 of an app that is not a source (Typed Up's own window) is nobody's.
        assert_eq!(source_for_chain(&["msedgewebview2.exe", "typedup.exe", "explorer.exe"]), None);
    }

    #[test]
    fn a_call_needs_input_and_output_in_one_family_even_in_different_processes() {
        let uses = [
            using(&["slack.exe", "slack.exe", "explorer.exe"], true, false),
            using(&["slack.exe", "explorer.exe"], false, true),
        ];
        assert_eq!(ids(&active_sources(&uses, all)), ["slack"]);
    }

    #[test]
    fn input_alone_or_output_alone_is_no_call() {
        let music = [using(&["chrome.exe"], false, true)];
        assert!(active_sources(&music, all).is_empty());
        let dictation = [using(&["zoom.exe"], true, false), using(&["slack.exe"], false, true)];
        assert!(active_sources(&dictation, all).is_empty(), "input and output of two apps are not a call");
    }

    #[test]
    fn several_at_once_come_in_registry_order_and_switches_leave_some_out() {
        let uses = [
            using(&["chrome.exe"], true, true),
            using(&["zoom.exe"], true, true),
            using(&["slack.exe"], true, true),
        ];
        assert_eq!(ids(&active_sources(&uses, all)), ["slack", "zoom", "chrome"]);
        let apps_only = active_sources(&uses, |s| s.kind == Kind::App);
        assert_eq!(ids(&apps_only), ["slack", "zoom"]);
    }
}

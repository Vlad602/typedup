//! The recordings for other programs and for a terminal: `typedup.exe --mcp` (a local MCP server on
//! stdin and stdout: Claude, Cursor) and `typedup.exe --meetings list | text <id> | search <words>`.
//! Lists the meetings, gives a transcript, searches the transcripts. Reads only, asks no network.
//! The Mac does the same in `Sources/Recorder/Meetings.swift`: the tools' names, schemas and texts
//! are the same there, change them in both.
//!
//! The other side of `--mcp` is a language model: it names a meeting only by an id the listing gave,
//! and nothing it sends is ever opened as a path.

use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use serde_json::{json, Value};

/// A finished recording in one of the Recordings folders.
pub struct Meeting {
    pub path: PathBuf,
    /// The file's name without ".m4a".
    pub name: String,
    /// When it started, in milliseconds since 1970 (the file's creation time).
    pub started: u64,
    pub seconds: f64,
    /// Its `.txt` is there.
    pub transcript: bool,
}

/// A moment as a clock on the wall shows it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct When {
    pub year: i64,
    pub month: u32,
    pub day: u32,
    pub hour: u32,
    pub minute: u32,
}

/// Milliseconds since 1970 as local time: Windows knows the time zone, this crate does not.
pub type Local<'a> = &'a dyn Fn(u64) -> When;

/// Milliseconds since 1970 as UTC (the tests' clock, and what the app hands Windows to make local).
pub fn utc(ms: u64) -> When {
    let (days, rest) = ((ms / 86_400_000) as i64, (ms / 1000 % 86_400) as u32);
    // Days to a date: Howard Hinnant's civil_from_days.
    let z = days + 719_468;
    let (era, doe) = (z.div_euclid(146_097), z.rem_euclid(146_097));
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (day, month) = ((doy - (153 * mp + 2) / 5 + 1) as u32, if mp < 10 { mp + 3 } else { mp - 9 } as u32);
    When { year: yoe + era * 400 + i64::from(month <= 2), month, day, hour: rest / 3600, minute: rest % 3600 / 60 }
}

/// The finished recordings in these folders, newest first (the main window's list is made of it).
// shortcut: the length is read from each file at every look; keep it if folders grow to hundreds.
pub fn scan(folders: &[PathBuf]) -> Vec<Meeting> {
    let mut found: Vec<Meeting> = crate::folders::recordings(folders)
        .into_iter()
        .filter_map(|path| {
            let seconds = crate::mp4::seconds(&mut std::fs::File::open(&path).ok()?)?;
            // No length: still being written (or broken) — not a recording to show.
            (seconds > 0.0).then_some(())?;
            let meta = std::fs::metadata(&path).ok()?;
            let started = meta.created().or_else(|_| meta.modified()).ok()?.duration_since(UNIX_EPOCH).ok()?;
            Some(Meeting {
                name: path.file_stem()?.to_string_lossy().into_owned(),
                started: started.as_millis() as u64,
                seconds,
                transcript: path.with_extension("txt").exists(),
                path,
            })
        })
        .collect();
    found.sort_by(|a, b| b.started.cmp(&a.started));
    found
}

/// What a client names a meeting by: opaque, the same for the same file at every look.
// shortcut: 32 bits of the path (FNV-1a); two files with one id would give the newer one, widen it then.
pub fn id(path: &Path) -> String {
    let hash = path.to_string_lossy().to_lowercase().bytes().fold(0x811c_9dc5_u32, |h, b| (h ^ u32::from(b)).wrapping_mul(0x0100_0193));
    format!("{hash:08x}")
}

/// "1 h 05 min", "45 min 10 s", "48 s": as the main window shows it (`length` in ui/main.js).
pub fn length(seconds: f64) -> String {
    let total = seconds.round() as u64;
    let (h, m, s) = (total / 3600, total % 3600 / 60, total % 60);
    match (h, m) {
        (0, 0) => format!("{s} s"),
        (0, _) => format!("{m} min {s:02} s"),
        _ => format!("{h} h {m:02} min"),
    }
}

/// "2026-11-27 09:00".
fn stamp(w: When) -> String {
    format!("{:04}-{:02}-{:02} {:02}:{:02}", w.year, w.month, w.day, w.hour, w.minute)
}

/// "Nov 27, 2026, 09:00 · 12 min 05 s": the line "Copy text" puts under the name (`meta` in ui/main.js).
fn heading(meeting: &Meeting, local: Local) -> String {
    const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    let w = local(meeting.started);
    let month = MONTHS[(w.month as usize).clamp(1, 12) - 1];
    format!("{month} {}, {}, {:02}:{:02} · {}", w.day, w.year, w.hour, w.minute, length(meeting.seconds))
}

pub const LIST_LIMIT: (usize, usize) = (20, 200);
pub const SEARCH_LIMIT: (usize, usize) = (20, 100);

// What a tool says about an argument it cannot take (the Mac says the same).
const LIMIT_WRONG: &str = "limit must be a whole number.";
const BEFORE_WRONG: &str = "before must be a date like 2026-12-02.";
const UNREADABLE: &str = "The transcript could not be read.";

/// "id must be a string that is not empty."
fn not_given(name: &str) -> String {
    format!("{name} must be a string that is not empty.")
}

/// `list_meetings`: a line for each, newest first; `before` is a day, "2026-12-02".
pub fn list(meetings: &[Meeting], limit: usize, before: Option<&str>, local: Local) -> Result<String, String> {
    if let Some(day) = before {
        let shaped = day.len() == 10 && day.bytes().enumerate().all(|(i, b)| if i == 4 || i == 7 { b == b'-' } else { b.is_ascii_digit() });
        if !shaped {
            return Err(BEFORE_WRONG.into());
        }
    }
    let lines: Vec<String> = meetings
        .iter()
        .map(|m| (m, stamp(local(m.started))))
        .filter(|(_, at)| before.is_none_or(|day| &at[..10] < day))
        .take(limit)
        .map(|(m, at)| format!("{} | {at} | {} | {} | transcript: {}", id(&m.path), length(m.seconds), m.name, if m.transcript { "yes" } else { "no" }))
        .collect();
    Ok(if lines.is_empty() { "No meetings.".into() } else { lines.join("\n") })
}

/// A transcript's text; `Ok(None)`: there is no transcript file. `Err`: there is one and it cannot be
/// read (not text, refused), or it is a link: one placed next to the recording would hand any file to
/// the client.
fn text(meeting: &Meeting) -> Result<Option<String>, String> {
    let file = meeting.path.with_extension("txt");
    match std::fs::symlink_metadata(&file) {
        Err(none) if none.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Ok(found) if found.is_file() => std::fs::read_to_string(&file).map(Some).map_err(|_| UNREADABLE.into()),
        _ => Err(UNREADABLE.into()),
    }
}

/// `get_transcript`: what "Copy text" gives. Only a meeting the listing holds now.
pub fn transcript(meetings: &[Meeting], asked: &str, local: Local) -> Result<String, String> {
    let meeting = meetings.iter().find(|m| id(&m.path) == asked).ok_or("No meeting with this id. list_meetings gives the ids.")?;
    let text = text(meeting)?.ok_or("No transcript yet.")?;
    Ok(format!("{}\n{}\n\n{text}", meeting.name, heading(meeting, local)))
}

/// `search_transcripts`: the lines that hold every word of the query, letter case aside; under each
/// meeting's own line, newest meeting first; `limit` counts the lines found.
pub fn search(meetings: &[Meeting], query: &str, limit: usize, local: Local) -> Result<String, String> {
    let words: Vec<String> = query.split_whitespace().map(str::to_lowercase).collect();
    if words.is_empty() {
        return Err(not_given("query"));
    }
    let (mut blocks, mut left) = (Vec::new(), limit);
    for meeting in meetings.iter().filter(|m| m.transcript) {
        if left == 0 {
            break;
        }
        let Ok(Some(text)) = text(meeting) else { continue };
        let lines: Vec<&str> = text
            .lines()
            .filter(|line| {
                let lower = line.to_lowercase();
                words.iter().all(|w| lower.contains(w.as_str()))
            })
            .take(left)
            .collect();
        if !lines.is_empty() {
            left -= lines.len();
            blocks.push(format!("{} | {} | {}\n{}", id(&meeting.path), stamp(local(meeting.started)), meeting.name, lines.join("\n")));
        }
    }
    Ok(if blocks.is_empty() { "No matches.".into() } else { blocks.join("\n\n") })
}

// The MCP server: one JSON-RPC 2.0 message on a line (the stdio transport).

// Not 2025-03-26: it obliges a server to take batches, and this one takes a message at a time.
const PROTOCOLS: [&str; 2] = ["2025-06-18", "2024-11-05"];

/// What `tools/list` answers: the tools, their words and schemas. The Mac has its own copy
/// (`Meetings.tools`), held to this file by `Scripts/meetings-test.py`.
fn tools() -> Value {
    serde_json::from_str(include_str!("meetings-tools.json")).expect("meetings-tools.json reads")
}

/// A tool's `limit`: the default when not given (or null), a whole number brought into 1..=max.
/// Anything else is said, not dropped: the model would believe its limit was kept.
fn limit(arguments: &Value, (default, max): (usize, usize)) -> Result<usize, String> {
    match &arguments["limit"] {
        Value::Null => Ok(default),
        Value::Number(n) => match n.as_f64() {
            Some(n) if n.fract() == 0.0 => Ok(n.clamp(1.0, max as f64) as usize),
            _ => Err(LIMIT_WRONG.into()),
        },
        _ => Err(LIMIT_WRONG.into()),
    }
}

/// A tool's argument that has to be there: a string, not empty.
fn given<'a>(arguments: &'a Value, name: &str) -> Result<&'a str, String> {
    arguments[name].as_str().filter(|s| !s.is_empty()).ok_or_else(|| not_given(name))
}

/// One tool's answer; `None`: no such tool. An argument of the wrong kind is the tool's error.
fn call(name: &str, arguments: &Value, meetings: &[Meeting], local: Local) -> Option<Result<String, String>> {
    Some(match name {
        "list_meetings" => limit(arguments, LIST_LIMIT).and_then(|limit| match &arguments["before"] {
            Value::Null => list(meetings, limit, None, local),
            Value::String(day) => list(meetings, limit, Some(day), local),
            _ => Err(BEFORE_WRONG.into()),
        }),
        "get_transcript" => given(arguments, "id").and_then(|id| transcript(meetings, id, local)),
        "search_transcripts" => given(arguments, "query").and_then(|query| search(meetings, query, limit(arguments, SEARCH_LIMIT)?, local)),
        _ => return None,
    })
}

/// The answer to one line from the client; `None` for a notification, for an answer sent to us (a
/// message without a method) and for an empty line.
pub fn answer(line: &str, version: &str, meetings: &dyn Fn() -> Vec<Meeting>, local: Local) -> Option<String> {
    if line.trim().is_empty() {
        return None;
    }
    let failed = |id: Value, code: i32, message: &str| Some(json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } }).to_string());
    let Ok(message) = serde_json::from_str::<Value>(line) else { return failed(Value::Null, -32700, "Parse error") };
    // A batch (2025-06-18 has none) or not a message at all.
    if !message.is_object() {
        return failed(Value::Null, -32600, "Invalid Request");
    }
    let method = message["method"].as_str()?;
    // No id: a notification ("notifications/initialized"), never answered.
    let id = message.get("id")?.clone();
    let params = &message["params"];
    let result = match method {
        "initialize" => {
            let theirs = params["protocolVersion"].as_str().unwrap_or_default();
            json!({
                "protocolVersion": if PROTOCOLS.contains(&theirs) { theirs } else { PROTOCOLS[0] },
                "capabilities": { "tools": {} },
                "serverInfo": { "name": "typedup", "version": version }
            })
        }
        "ping" => json!({}),
        "tools/list" => json!({ "tools": tools() }),
        "tools/call" => match call(params["name"].as_str().unwrap_or_default(), &params["arguments"], &meetings(), local) {
            Some(said) => json!({ "content": [{ "type": "text", "text": said.as_deref().unwrap_or_else(|e| e) }], "isError": said.is_err() }),
            None => return failed(id, -32602, "Unknown tool"),
        },
        _ => return failed(id, -32601, "Method not found"),
    };
    Some(json!({ "jsonrpc": "2.0", "id": id, "result": result }).to_string())
}

// The command line.

pub const MCP: &str = "--mcp";
pub const MEETINGS: &str = "--meetings";
pub const USAGE: &str = "Usage: --mcp | --meetings list | --meetings text <id> | --meetings search <words>";

pub enum Ask {
    Mcp,
    List,
    Text(String),
    Search(String),
}

pub struct Asked {
    pub ask: Ask,
    /// `--data <folder>`, right after the mode: a test hook, that folder instead of the app's own.
    pub data: Option<PathBuf>,
}

/// What the program was started for (its arguments without its own name): `None` when not for this
/// (the first argument is neither `--mcp` nor `--meetings`), `Err` with what to say when it is unclear.
pub fn asked(args: &[String]) -> Option<Result<Asked, &'static str>> {
    let mode = args.first().filter(|a| *a == MCP || *a == MEETINGS)?;
    let (data, rest) = match args.get(1).map(String::as_str) {
        Some("--data") => match args.get(2) {
            Some(folder) => (Some(PathBuf::from(folder)), &args[3..]),
            None => return Some(Err(USAGE)),
        },
        _ => (None, &args[1..]),
    };
    let rest: Vec<&str> = rest.iter().map(String::as_str).collect();
    let ask = match (mode.as_str(), rest.as_slice()) {
        (MCP, []) => Ask::Mcp,
        (MEETINGS, ["list"]) => Ask::List,
        (MEETINGS, ["text", id]) => Ask::Text(id.to_string()),
        (MEETINGS, ["search", words @ ..]) if !words.is_empty() => Ask::Search(words.join(" ")),
        _ => return Some(Err(USAGE)),
    };
    Some(Ok(Asked { ask, data }))
}

/// Does what was asked; the exit code. `--mcp` serves until its input ends; nothing but protocol
/// messages goes to `output` then. `--meetings` prints the tools' texts, as many as a tool may give.
pub fn run(ask: &Ask, version: &str, meetings: &dyn Fn() -> Vec<Meeting>, local: Local, input: impl BufRead, mut output: impl Write, mut errors: impl Write) -> i32 {
    let said = match ask {
        Ask::Mcp => {
            for line in input.split(b'\n') {
                let Ok(line) = line else { break };
                // Not text at all is not JSON either: the same "Parse error".
                let line = String::from_utf8(line).unwrap_or_else(|_| "?".into());
                if let Some(reply) = answer(&line, version, meetings, local) {
                    if writeln!(output, "{reply}").and_then(|_| output.flush()).is_err() {
                        break; // the client is gone
                    }
                }
            }
            return 0;
        }
        Ask::List => list(&meetings(), LIST_LIMIT.1, None, local),
        Ask::Text(id) => transcript(&meetings(), id, local),
        Ask::Search(query) => search(&meetings(), query, SEARCH_LIMIT.1, local),
    };
    match said {
        Ok(text) => {
            let _ = writeln!(output, "{text}").and_then(|_| output.flush());
            0
        }
        Err(why) => {
            let _ = writeln!(errors, "{why}");
            1
        }
    }
}

/// What "Copy Setup Command" (Settings → Help) puts on the clipboard: Claude Code's command that adds
/// this program as a local MCP server. The path in double quotes: spaces survive ("Typed Up"), and
/// PowerShell and cmd both take it; a Windows path cannot hold a quote. The Mac: `MeetingsSetup`.
// shortcut: a `$` or a backtick in the path is read by PowerShell, a `%` by cmd, and no quoting suits both; the README's JSON is the way then.
pub fn setup_command(exe: &Path) -> String {
    format!("claude mcp add --scope user typedup -- \"{}\" --mcp", exe.display())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn setup_command_quotes_the_path() {
        assert_eq!(
            setup_command(Path::new(r"C:\Users\me\AppData\Local\Typed Up\typedup.exe")),
            r#"claude mcp add --scope user typedup -- "C:\Users\me\AppData\Local\Typed Up\typedup.exe" --mcp"#
        );
    }

    /// The smallest file `mp4::seconds` takes: a movie header saying `seconds` (timescale 1).
    fn m4a(seconds: u32) -> Vec<u8> {
        let mut mvhd = vec![0u8; 12]; // version and flags, created, modified
        mvhd.extend(1u32.to_be_bytes());
        mvhd.extend(seconds.to_be_bytes());
        let atom = |kind: &[u8; 4], body: &[u8]| [&(body.len() as u32 + 8).to_be_bytes()[..], kind, body].concat();
        atom(b"moov", &atom(b"mvhd", &mvhd))
    }

    /// Two made-up meetings, the ones the Mac's check has (`Scripts/meetings-test.py`). There they are
    /// rows of the app's list: one is renamed, one has a link where its transcript goes, a third has
    /// no transcript and a fourth no file. Here they are files in a folder.
    fn made_up() -> (PathBuf, Vec<Meeting>) {
        let dir = std::env::temp_dir().join(format!("typedup-meetings-{}-{:?}", std::process::id(), std::thread::current().id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("Weekly sync.m4a"), m4a(3900)).unwrap();
        std::fs::write(dir.join("Weekly sync.txt"), "Me [00:07]: The budget is ready.\n\nSpeaker 2 [00:12]: Send the Budget on Tuesday.\n\nMe [00:20]: Tuesday works.\n").unwrap();
        std::fs::write(dir.join("Standup.m4a"), m4a(48)).unwrap();
        std::fs::write(dir.join("notes.txt"), "not a recording").unwrap();
        std::fs::write(dir.join("Unfinished.m4a"), b"").unwrap();
        let mut meetings = scan(&[dir.clone()]);
        assert_eq!(meetings.len(), 2, "the unfinished file is not a meeting");
        // The files' own times are now: the made-up ones are 2026-12-03 14:30 and 2026-11-27 09:00 UTC.
        for m in &mut meetings {
            m.started = if m.name == "Standup" { 1_796_308_200_000 } else { 1_795_770_000_000 };
        }
        meetings.sort_by(|a, b| b.started.cmp(&a.started));
        (dir, meetings)
    }

    #[test]
    fn clock_and_length() {
        assert_eq!(utc(1_795_770_000_000), When { year: 2026, month: 11, day: 27, hour: 9, minute: 0 });
        assert_eq!(utc(951_782_400_000), When { year: 2000, month: 2, day: 29, hour: 0, minute: 0 });
        assert_eq!(utc(0), When { year: 1970, month: 1, day: 1, hour: 0, minute: 0 });
        assert_eq!([length(3900.0), length(2710.2), length(47.6), length(0.2)], ["1 h 05 min", "45 min 10 s", "48 s", "0 s"]);
    }

    #[test]
    fn the_texts() {
        let (dir, meetings) = made_up();
        let (standup, weekly) = (id(&dir.join("Standup.m4a")), id(&dir.join("Weekly sync.m4a")));
        assert_eq!(
            list(&meetings, 20, None, &utc).unwrap(),
            format!("{standup} | 2026-12-03 14:30 | 48 s | Standup | transcript: no\n{weekly} | 2026-11-27 09:00 | 1 h 05 min | Weekly sync | transcript: yes")
        );
        assert_eq!(list(&meetings, 1, None, &utc).unwrap().lines().count(), 1);
        assert!(list(&meetings, 20, Some("2026-12-03"), &utc).unwrap().starts_with(&weekly));
        assert_eq!(list(&meetings, 20, Some("2026-11-27"), &utc).unwrap(), "No meetings.");
        assert_eq!(list(&meetings, 20, Some("yesterday"), &utc), Err(BEFORE_WRONG.into()));

        assert_eq!(
            transcript(&meetings, &weekly, &utc).unwrap(),
            "Weekly sync\nNov 27, 2026, 09:00 · 1 h 05 min\n\nMe [00:07]: The budget is ready.\n\nSpeaker 2 [00:12]: Send the Budget on Tuesday.\n\nMe [00:20]: Tuesday works.\n"
        );
        assert_eq!(transcript(&meetings, &standup, &utc), Err("No transcript yet.".into()));
        // A path is not an id, whatever it points at.
        let path = dir.join("Weekly sync.m4a").to_string_lossy().into_owned();
        assert_eq!(transcript(&meetings, &path, &utc), Err("No meeting with this id. list_meetings gives the ids.".into()));
        assert!(transcript(&meetings, "../notes", &utc).is_err());

        assert_eq!(
            search(&meetings, "tuesday BUDGET", 20, &utc).unwrap(),
            format!("{weekly} | 2026-11-27 09:00 | Weekly sync\nSpeaker 2 [00:12]: Send the Budget on Tuesday.")
        );
        assert_eq!(search(&meetings, "tuesday", 20, &utc).unwrap().lines().count(), 3);
        assert_eq!(search(&meetings, "tuesday", 1, &utc).unwrap().lines().count(), 2, "the limit counts lines");
        assert_eq!(search(&meetings, "invoice", 20, &utc).unwrap(), "No matches.");
        assert_eq!(search(&meetings, "  ", 20, &utc), Err("query must be a string that is not empty.".into()));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_link_is_not_a_transcript() {
        let (dir, meetings) = made_up();
        std::os::unix::fs::symlink(dir.join("notes.txt"), dir.join("Standup.txt")).unwrap();
        let meetings: Vec<Meeting> = meetings.into_iter().map(|m| Meeting { transcript: true, ..m }).collect();
        assert_eq!(transcript(&meetings, &id(&dir.join("Standup.m4a")), &utc), Err(UNREADABLE.into()));
        assert_eq!(search(&meetings, "recording", 20, &utc).unwrap(), "No matches.");
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// "No transcript yet." only when there is no file: one that is there and is not text says so.
    #[test]
    fn a_transcript_that_cannot_be_read() {
        let (dir, meetings) = made_up();
        let standup = id(&dir.join("Standup.m4a"));
        assert_eq!(transcript(&meetings, &standup, &utc), Err("No transcript yet.".into()));
        std::fs::write(dir.join("Standup.txt"), [0xff, 0xfe, b'x']).unwrap();
        assert_eq!(transcript(&meetings, &standup, &utc), Err("The transcript could not be read.".into()));
        assert_eq!(search(&meetings, "x", 20, &utc).unwrap(), "No matches.");
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// An argument of the wrong kind is said, never dropped.
    #[test]
    fn the_arguments() {
        let (dir, meetings) = made_up();
        let said = |name: &str, arguments: Value| call(name, &arguments, &meetings, &utc).unwrap();
        let lines = |said: Result<String, String>| said.unwrap().lines().count();
        assert_eq!(lines(said("list_meetings", json!({}))), 2);
        assert_eq!(lines(said("list_meetings", json!({ "limit": null, "before": null }))), 2);
        assert_eq!(lines(said("list_meetings", Value::Null)), 2);
        assert_eq!(lines(said("list_meetings", json!({ "limit": 1 }))), 1);
        assert_eq!(lines(said("list_meetings", json!({ "limit": 1.0 }))), 1);
        assert_eq!(lines(said("list_meetings", json!({ "limit": -5 }))), 1);
        assert_eq!(lines(said("list_meetings", json!({ "limit": 1e30 }))), 2);
        for wrong in [json!("5"), json!(2.5), json!(true), json!([1]), json!({})] {
            assert_eq!(said("list_meetings", json!({ "limit": wrong })), Err("limit must be a whole number.".into()), "{wrong}");
            assert_eq!(said("search_transcripts", json!({ "query": "budget", "limit": wrong })), Err("limit must be a whole number.".into()), "{wrong}");
        }
        for wrong in [json!(20261202), json!("yesterday"), json!("2026-12-2"), json!(""), json!(false)] {
            assert_eq!(said("list_meetings", json!({ "before": wrong })), Err("before must be a date like 2026-12-02.".into()), "{wrong}");
        }
        for wrong in [Value::Null, json!(""), json!(7), json!(["budget"])] {
            assert_eq!(said("get_transcript", json!({ "id": wrong })), Err("id must be a string that is not empty.".into()), "{wrong}");
            assert_eq!(said("search_transcripts", json!({ "query": wrong })), Err("query must be a string that is not empty.".into()), "{wrong}");
        }
        assert_eq!(said("get_transcript", json!({})), Err("id must be a string that is not empty.".into()));
        assert_eq!(said("search_transcripts", json!({ "query": "   " })), Err("query must be a string that is not empty.".into()));
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A whole session, as a client holds it: what comes back for each line sent.
    #[test]
    fn a_session() {
        let (dir, meetings) = made_up();
        let weekly = id(&dir.join("Weekly sync.m4a"));
        let again = || meetings.iter().map(|m| Meeting { path: m.path.clone(), name: m.name.clone(), ..*m }).collect::<Vec<_>>();
        let call = |id: u32, name: &str, arguments: Value| json!({ "jsonrpc": "2.0", "id": id, "method": "tools/call", "params": { "name": name, "arguments": arguments } }).to_string();
        let sent = [
            r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#.to_string(),
            r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.to_string(),
            String::new(),
            r#"{"jsonrpc":"2.0","id":"p","method":"ping"}"#.to_string(),
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.to_string(),
            call(3, "list_meetings", json!({ "limit": 1000 })),
            call(4, "get_transcript", json!({ "id": weekly })),
            call(5, "search_transcripts", json!({ "query": "budget", "limit": 1 })),
            call(6, "get_transcript", json!({ "id": dir.join("notes.txt") })),
            call(7, "delete_meeting", json!({})),
            r#"{"jsonrpc":"2.0","id":8,"method":"resources/list"}"#.to_string(),
            "not json".to_string(),
            r#"{"jsonrpc":"2.0","id":9,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#.to_string(),
            // An answer sent to us: nothing back.
            r#"{"jsonrpc":"2.0","id":10,"result":{}}"#.to_string(),
            r#"{"jsonrpc":"2.0","id":11,"error":{"code":-32601,"message":"Method not found"}}"#.to_string(),
            r#"[{"jsonrpc":"2.0","id":12,"method":"ping"}]"#.to_string(),
            r#"{"jsonrpc":"2.0","id":13,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#.to_string(),
            call(14, "list_meetings", json!({ "limit": "5" })),
            call(15, "get_transcript", json!({})),
        ];
        let mut output = Vec::new();
        let code = run(&Ask::Mcp, "9.9.9", &again, &utc, sent.join("\n").as_bytes(), &mut output, std::io::sink());
        assert_eq!(code, 0);
        let got: Vec<Value> = String::from_utf8(output).unwrap().lines().map(|l| serde_json::from_str(l).expect("a message on each line")).collect();
        assert_eq!(got.len(), 15, "no answer to the notification, to the empty line and to the answers sent to us");
        assert!(got.iter().all(|m| m["jsonrpc"] == "2.0"));
        let text = |m: &Value| m["result"]["content"][0]["text"].as_str().unwrap_or_default().to_string();

        assert_eq!(got[0]["id"], 1);
        assert_eq!(got[0]["result"], json!({ "protocolVersion": "2024-11-05", "capabilities": { "tools": {} }, "serverInfo": { "name": "typedup", "version": "9.9.9" } }));
        assert_eq!(got[1], json!({ "jsonrpc": "2.0", "id": "p", "result": {} }));
        let names: Vec<&str> = got[2]["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert_eq!(names, ["list_meetings", "get_transcript", "search_transcripts"]);
        assert_eq!(got[2]["result"]["tools"][1]["inputSchema"]["required"], json!(["id"]));
        let limits = |tool: usize| { let l = &got[2]["result"]["tools"][tool]["inputSchema"]["properties"]["limit"]; (l["default"].as_u64().unwrap() as usize, l["maximum"].as_u64().unwrap() as usize) };
        assert_eq!((limits(0), limits(2)), (LIST_LIMIT, SEARCH_LIMIT), "the schema says the limits the code keeps");
        assert_eq!(text(&got[3]).lines().count(), 2);
        assert_eq!(got[3]["result"]["isError"], false);
        assert!(text(&got[4]).starts_with("Weekly sync\nNov 27, 2026, 09:00 · 1 h 05 min\n\nMe [00:07]:"));
        assert_eq!(text(&got[5]), format!("{weekly} | 2026-11-27 09:00 | Weekly sync\nMe [00:07]: The budget is ready."));
        assert_eq!((text(&got[6]).as_str(), &got[6]["result"]["isError"]), ("No meeting with this id. list_meetings gives the ids.", &json!(true)));
        assert_eq!((&got[7]["id"], &got[7]["error"]["code"]), (&json!(7), &json!(-32602)));
        assert_eq!((&got[8]["id"], &got[8]["error"]["code"]), (&json!(8), &json!(-32601)));
        assert_eq!((&got[9]["id"], &got[9]["error"]["code"]), (&Value::Null, &json!(-32700)));
        assert_eq!(got[10]["result"]["protocolVersion"], "2025-06-18");
        assert_eq!((&got[11]["id"], &got[11]["error"]["code"]), (&Value::Null, &json!(-32600)), "a batch");
        assert_eq!((&got[12]["id"], &got[12]["result"]["protocolVersion"]), (&json!(13), &json!("2025-06-18")), "2025-03-26 is not offered");
        assert_eq!((text(&got[13]).as_str(), &got[13]["result"]["isError"]), ("limit must be a whole number.", &json!(true)));
        assert_eq!((text(&got[14]).as_str(), &got[14]["result"]["isError"]), ("id must be a string that is not empty.", &json!(true)));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn the_command_line() {
        let args = |line: &str| line.split(' ').map(String::from).collect::<Vec<_>>();
        assert!(asked(&[]).is_none());
        assert!(asked(&args("--background")).is_none());
        assert!(asked(&args("--background --mcp")).is_none(), "only as the first argument");
        assert!(matches!(asked(&args("--mcp")), Some(Ok(Asked { ask: Ask::Mcp, data: None }))));
        assert!(matches!(asked(&args("--mcp --data D:\\x")), Some(Ok(Asked { ask: Ask::Mcp, data: Some(_) }))));
        assert!(matches!(asked(&args("--meetings list")), Some(Ok(Asked { ask: Ask::List, .. }))));
        assert!(matches!(asked(&args("--meetings --data x text 1a2b3c4d")), Some(Ok(Asked { ask: Ask::Text(id), data: Some(_) })) if id == "1a2b3c4d"));
        assert!(matches!(asked(&args("--meetings search budget tuesday")), Some(Ok(Asked { ask: Ask::Search(q), .. })) if q == "budget tuesday"));
        assert!(matches!(asked(&args("--meetings search --transcribe-worker")), Some(Ok(Asked { ask: Ask::Search(q), .. })) if q == "--transcribe-worker"));
        for unclear in ["--meetings", "--meetings text", "--meetings search", "--meetings list all", "--mcp list", "--mcp --data", "--meetings list --data x"] {
            assert!(matches!(asked(&args(unclear)), Some(Err(USAGE))), "{unclear}");
        }

        let (dir, meetings) = made_up();
        let again = || meetings.iter().map(|m| Meeting { path: m.path.clone(), name: m.name.clone(), ..*m }).collect::<Vec<_>>();
        let (mut output, mut errors) = (Vec::new(), Vec::new());
        assert_eq!(run(&Ask::Search("works".into()), "1", &again, &utc, std::io::empty(), &mut output, &mut errors), 0);
        assert!(String::from_utf8(output).unwrap().ends_with("Me [00:20]: Tuesday works.\n"));
        let mut output = Vec::new();
        assert_eq!(run(&Ask::Text("nope".into()), "1", &again, &utc, std::io::empty(), &mut output, &mut errors), 1);
        assert!(output.is_empty());
        assert_eq!(String::from_utf8(errors).unwrap(), "No meeting with this id. list_meetings gives the ids.\n");
        std::fs::remove_dir_all(dir).unwrap();
    }
}

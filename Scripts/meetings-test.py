#!/usr/bin/env python3
"""`--mcp` and `--meetings` of the Mac app (Sources/Recorder/Meetings.swift), against the built program
and a made-up list of recordings: `swift build --product Recorder && python3 Scripts/meetings-test.py`.

The same meetings, session and texts as the Windows check (windows/core/src/meetings.rs, `tests`);
the tools' words and schemas are held to windows/core/src/meetings-tools.json.
"""
import json, os, subprocess, sys, tempfile
from pathlib import Path

repo = Path(__file__).resolve().parent.parent
program = sys.argv[1] if len(sys.argv) > 1 else subprocess.run(
    ["swift", "build", "--product", "Recorder", "--show-bin-path"], cwd=repo, capture_output=True, text=True, check=True
).stdout.strip() + "/Recorder"

TRANSCRIPT = "Me [00:07]: The budget is ready.\n\nSpeaker 2 [00:12]: Send the Budget on Tuesday.\n\nMe [00:20]: Tuesday works.\n"
STANDUP, WEEKLY = "1111aaaa", "2222bbbb"

with tempfile.TemporaryDirectory() as tmp:
    data = Path(tmp) / "data"
    (data / "Recordings").mkdir(parents=True)
    (data / "Transcripts").mkdir()
    for name in ["Standup.m4a", "Meeting 2026-11-27, 09.00.m4a"]:
        (data / "Recordings" / name).write_bytes(b"")
    (data / "Transcripts" / "Meeting 2026-11-27, 09.00.txt").write_text(TRANSCRIPT, encoding="utf-8")
    secret = Path(tmp) / "secret.txt"
    secret.write_text("Me [00:01]: not a recording\n", encoding="utf-8")
    # A link where a transcript goes is not a transcript.
    (data / "Transcripts" / "Standup.txt").symlink_to(secret)
    (data / "recordings.json").write_text(json.dumps([
        # Renamed in the app: the name is not the file's.
        {"id": "2222BBBB-0000-4000-8000-000000000002", "name": "Weekly sync", "fileName": "Meeting 2026-11-27, 09.00.m4a",
         "startedAt": "2026-11-27T09:00:00Z", "duration": 3900},
        {"id": "1111AAAA-0000-4000-8000-000000000001", "name": "Standup", "fileName": "Standup.m4a",
         "startedAt": "2026-12-03T14:30:00Z", "duration": 47.6},
        # Its file is gone: not in the list.
        {"id": "3333CCCC-0000-4000-8000-000000000003", "name": "Gone", "fileName": "Gone.m4a",
         "startedAt": "2026-12-04T10:00:00Z", "duration": 60},
    ]), encoding="utf-8")
    before = sorted((str(p.relative_to(data)), p.lstat().st_mtime_ns) for p in data.rglob("*"))

    def run(*args, stdin=""):
        return subprocess.run([program, *args], input=stdin, capture_output=True, text=True, timeout=60, env={**os.environ, "TZ": "UTC"})

    def same(got, want, what):
        if got != want:
            sys.exit(f"FAILED: {what}\n  got:  {got!r}\n  want: {want!r}")

    # The command line.
    listed = run("--meetings", "--data", str(data), "list")
    same((listed.returncode, listed.stdout), (0,
         f"{STANDUP} | 2026-12-03 14:30 | 48 s | Standup | transcript: yes\n"
         f"{WEEKLY} | 2026-11-27 09:00 | 1 h 05 min | Weekly sync | transcript: yes\n"), "--meetings list")
    text = run("--meetings", "--data", str(data), "text", WEEKLY)
    same((text.returncode, text.stdout), (0, f"Weekly sync\nNov 27, 2026, 09:00 · 1 h 05 min\n\n{TRANSCRIPT}\n"), "--meetings text")
    found = run("--meetings", "--data", str(data), "search", "tuesday", "BUDGET")
    same((found.returncode, found.stdout), (0, f"{WEEKLY} | 2026-11-27 09:00 | Weekly sync\nSpeaker 2 [00:12]: Send the Budget on Tuesday.\n"), "--meetings search")
    for args, code, said in [
        (["text", "nope"], 1, "No meeting with this id. list_meetings gives the ids.\n"),
        (["text", STANDUP], 1, "No transcript yet.\n"),
        (["text", str(secret)], 1, "No meeting with this id. list_meetings gives the ids.\n"),
        (["text"], 64, "Usage: --mcp | --meetings list | --meetings text <id> | --meetings search <words>\n"),
        ([], 64, "Usage: --mcp | --meetings list | --meetings text <id> | --meetings search <words>\n"),
    ]:
        got = run("--meetings", "--data", str(data), *args)
        same((got.returncode, got.stdout, got.stderr), (code, "", said), f"--meetings {' '.join(args)}")

    # A whole session, as a client holds it.
    def call(id, name, arguments):
        return json.dumps({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {"name": name, "arguments": arguments}})
    sent = [
        '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}',
        '{"jsonrpc":"2.0","method":"notifications/initialized"}',
        "",
        '{"jsonrpc":"2.0","id":"p","method":"ping"}',
        '{"jsonrpc":"2.0","id":2,"method":"tools/list"}',
        call(3, "list_meetings", {"limit": 1000}),
        call(4, "get_transcript", {"id": WEEKLY}),
        call(5, "search_transcripts", {"query": "budget", "limit": 1}),
        call(6, "get_transcript", {"id": str(secret)}),
        call(7, "delete_meeting", {}),
        '{"jsonrpc":"2.0","id":8,"method":"resources/list"}',
        "not json",
        '{"jsonrpc":"2.0","id":9,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}',
        call(10, "list_meetings", {"before": "2026-12-03"}),
        call(11, "search_transcripts", {"query": "recording"}),
    ]
    session = run("--mcp", "--data", str(data), stdin="\n".join(sent) + "\n")
    same((session.returncode, session.stderr), (0, ""), "--mcp ends with its input, and says nothing aside")
    got = [json.loads(line) for line in session.stdout.splitlines()]  # nothing but messages on stdout
    same(len(got), 13, "an answer to each request, none to the notification and the empty line")
    said = lambda m: (m["result"]["content"][0]["text"], m["result"]["isError"])
    version = got[0]["result"]["serverInfo"].pop("version")
    same(got[0], {"jsonrpc": "2.0", "id": 1, "result": {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}}, "serverInfo": {"name": "typedup"}}}, "initialize")
    same(got[1], {"jsonrpc": "2.0", "id": "p", "result": {}}, "ping")
    same(got[2]["result"], {"tools": json.loads((repo / "windows/core/src/meetings-tools.json").read_text(encoding="utf-8"))}, "tools/list is what Windows gives")
    same(said(got[3]), (listed.stdout.rstrip("\n"), False), "list_meetings")
    same(said(got[4]), (f"Weekly sync\nNov 27, 2026, 09:00 · 1 h 05 min\n\n{TRANSCRIPT}", False), "get_transcript")
    same(said(got[5]), (f"{WEEKLY} | 2026-11-27 09:00 | Weekly sync\nMe [00:07]: The budget is ready.", False), "search_transcripts, one line")
    same(said(got[6]), ("No meeting with this id. list_meetings gives the ids.", True), "a path is not an id")
    same((got[7]["id"], got[7]["error"]["code"]), (7, -32602), "an unknown tool")
    same((got[8]["id"], got[8]["error"]["code"]), (8, -32601), "an unknown method")
    same((got[9]["id"], got[9]["error"]["code"]), (None, -32700), "a line that is not JSON")
    same(got[10]["result"]["protocolVersion"], "2025-06-18", "an unknown protocol version")
    same(said(got[11]), (f"{WEEKLY} | 2026-11-27 09:00 | 1 h 05 min | Weekly sync | transcript: yes", False), "list_meetings before a day")
    same(said(got[12]), ("No matches.", False), "a link is not searched")

    same(sorted((str(p.relative_to(data)), p.lstat().st_mtime_ns) for p in data.rglob("*")), before, "nothing in the data folder was written")
    print(f"meetings-test: ok (version {version})")

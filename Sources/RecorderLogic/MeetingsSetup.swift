/// What "Copy Setup Command" (Settings → Help) puts on the clipboard: Claude Code's command that adds
/// this app as a local MCP server (`--mcp`). Windows builds the same line in `windows/core/src/meetings.rs`.
public enum MeetingsSetup {
    /// The path goes in double quotes, so spaces survive ("Typed Up.app"); what a shell still reads
    /// inside them (\ " $ `) gets a backslash.
    public static func claudeCommand(executable: String) -> String {
        var quoted = ""
        for character in executable {
            if "\\\"$`".contains(character) { quoted.append("\\") }
            quoted.append(character)
        }
        return "claude mcp add --scope user typedup -- \"\(quoted)\" --mcp"
    }
}

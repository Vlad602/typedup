import Foundation

/// What build is running — shown in Settings and the tray menu, and logged at launch.
///
/// `CFBundleShortVersionString` is the version people see: "1.0" in a build made to be run from
/// the repository, the version given to `Scripts/release.sh` in a release.
/// `CFBundleVersion` and `GitCommit` are stamped by `Scripts/build-app.sh` from git:
/// the build number is the commit count (grows with every merged change) and the commit is
/// the exact source the build came from, with `+` when it had uncommitted code changes. Without
/// that every build read "1.0 (1)" and two builds could not be told apart.
enum AppInfo {
    private static var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }

    /// The app's name as macOS shows it — for texts and file names that carry it.
    static var name: String { info["CFBundleName"] as? String ?? "Typed Up" }

    static var version: String { info["CFBundleShortVersionString"] as? String ?? "?" }
    static var build: String { info["CFBundleVersion"] as? String ?? "?" }
    static var commit: String? { info["GitCommit"] as? String }
    /// Made by `Scripts/release.sh` to be given out — as opposed to a build that is run from the
    /// repository. A release updates itself (`Updater`); the other must not.
    static var isRelease: Bool { info["ReleaseBuild"] as? Bool ?? false }
    /// A release made to be tried, not given out (`Scripts/release.sh --test`): the knobs that
    /// stand in for the store work in it (`Licensing`).
    static var isTestRelease: Bool { info["TestRelease"] as? Bool ?? false }

    /// "1.0 (63) · 1b09809"
    static var display: String {
        "\(version) (\(build))" + (commit.map { " · \($0)" } ?? "")
    }
}

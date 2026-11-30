import Foundation

/// Puts a new version of the app in the place of the installed one in a single step.
///
/// The two folders trade places (`renamex_np`, `RENAME_SWAP`): at no moment is the app missing
/// from where it lives, and nothing is half-copied — a power cut or a logout in the middle leaves
/// either the old version or the new one, whole. The version that was installed ends up where the
/// new one was: that is the way back if the new one does not start.
///
/// The folder the new version waits in has no `.app` in its name, on purpose: macOS registers
/// every `.app` it comes across, and a second copy of the app, newer than the installed one, is
/// what it may open instead of it.
public enum BundleSwap {
    public struct Problem: Error, Equatable, Sendable, CustomStringConvertible {
        public var what: String
        public var description: String { what }
    }

    /// `a` and `b` trade places. Both must exist, on one volume.
    public static func exchange(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Problem(what: "exchange: errno \(errno) (\(String(cString: strerror(errno))))")
        }
    }

    /// `new` takes the place of `installed`. Returns where the version that was installed is now.
    ///
    /// On one volume that is `new`'s old place. Across volumes (the app on an external disk, the
    /// data folder at home) folders cannot trade places: the new version is first copied to a
    /// hidden folder beside the installed one, and trades places with it from there — the copy is
    /// the slow part and happens before anything is touched. `copyBeside`: take that road even
    /// on one volume (the regression check does).
    public static func install(_ new: URL, over installed: URL, copyBeside: Bool = false) throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: new.path), fm.fileExists(atPath: installed.path) else {
            throw Problem(what: "install: one of the two is not there")
        }
        if !copyBeside {
            if renamex_np(new.path, installed.path, UInt32(RENAME_SWAP)) == 0 { return new }
            // Another volume, or a file system that cannot swap: the road through a copy.
            guard errno == EXDEV || errno == ENOTSUP else {
                throw Problem(what: "install: errno \(errno) (\(String(cString: strerror(errno))))")
            }
        }
        let beside = installed.deletingLastPathComponent()
            .appendingPathComponent(".\(installed.deletingPathExtension().lastPathComponent)-update-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try fm.copyItem(at: new, to: beside)
        } catch {
            try? fm.removeItem(at: beside)
            throw Problem(what: "install: can't copy beside the app: \((error as NSError).domain)#\((error as NSError).code)")
        }
        if renamex_np(beside.path, installed.path, UInt32(RENAME_SWAP)) == 0 {
            try? fm.removeItem(at: new)   // its copy is in place now
            return beside
        }
        // No swap on this file system at all: two renames, the old version out and the new one in.
        // Not one step — if the second fails, the first is undone.
        let swapError = errno
        let aside = beside.deletingLastPathComponent()
            .appendingPathComponent(beside.lastPathComponent + "-previous", isDirectory: true)
        guard swapError == ENOTSUP, rename(installed.path, aside.path) == 0 else {
            try? fm.removeItem(at: beside)
            throw Problem(what: "install: errno \(swapError) (\(String(cString: strerror(swapError))))")
        }
        guard rename(beside.path, installed.path) == 0 else {
            let renameError = errno
            _ = rename(aside.path, installed.path)
            try? fm.removeItem(at: beside)
            throw Problem(what: "install: errno \(renameError) (\(String(cString: strerror(renameError))))")
        }
        try? fm.removeItem(at: new)
        return aside
    }
}

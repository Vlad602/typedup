import Foundation
import Security

/// The checks an update passes between "downloaded" and "put in place". The list of releases is
/// signed and names the archive's sha256 (`ReleaseFeed`), so by now the archive is the one we
/// published; these checks are about what is inside it.
///
/// - It is this app, in the version the list promised.
/// - It is signed by whoever signed the copy that is running — the same rule macOS applies to
///   the app's permissions. An update signed otherwise would lose the microphone and screen
///   recording permissions without a word, so it is refused instead (a release made with the
///   wrong certificate is caught here, on the first Mac, not by everyone's missing recordings).
/// - It starts: asked for its version, it answers. A build that cannot do that would leave the
///   app unable to fetch the release that fixes it.
public enum UpdateBundle {
    public enum Problem: Error, Equatable, Sendable {
        /// Not what the list said: another app, another version or build. The text says which.
        case wrongApp(String)
        /// Damaged, or signed by someone other than the signer of this copy. The number is macOS's.
        case wrongSignature(Int32)
        case doesNotStart(String)
        case unpacking(String)
    }

    // MARK: - Who signed what

    /// The rule the running program's signature satisfies ("this identifier, this certificate").
    public static func requirementOfThisProcess() throws -> SecRequirement {
        var code: SecCode?
        var status = SecCodeCopySelf([], &code)
        guard status == errSecSuccess, let code else { throw Problem.wrongSignature(status) }
        var staticCode: SecStaticCode?
        status = SecCodeCopyStaticCode(code, [], &staticCode)
        guard status == errSecSuccess, let staticCode else { throw Problem.wrongSignature(status) }
        return try requirement(of: staticCode)
    }

    /// The same rule, read from a bundle on disk.
    public static func requirement(ofBundleAt bundle: URL) throws -> SecRequirement {
        try requirement(of: staticCode(bundle))
    }

    public static func text(of requirement: SecRequirement) -> String {
        var text: CFString?
        SecRequirementCopyString(requirement, [], &text)
        return (text as String?) ?? "?"
    }

    /// An ad-hoc signature names one exact build ("cdhash …"): nothing else can ever satisfy it,
    /// so a copy signed that way cannot be updated in place.
    public static func isAdHoc(_ requirement: SecRequirement) -> Bool {
        text(of: requirement).hasPrefix("cdhash")
    }

    private static func staticCode(_ bundle: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(bundle as CFURL, [], &code)
        guard status == errSecSuccess, let code else { throw Problem.wrongSignature(status) }
        return code
    }

    private static func requirement(of code: SecStaticCode) throws -> SecRequirement {
        var requirement: SecRequirement?
        let status = SecCodeCopyDesignatedRequirement(code, [], &requirement)
        guard status == errSecSuccess, let requirement else { throw Problem.wrongSignature(status) }
        return requirement
    }

    // MARK: - The checks

    /// The bundle is `identifier` in this version and build, whole, and signed to `requirement`.
    public static func check(_ bundle: URL, identifier: String, version: String, build: Int,
                             signedLike requirement: SecRequirement) throws {
        let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        let found = (info["CFBundleIdentifier"] as? String ?? "?", info["CFBundleShortVersionString"] as? String ?? "?",
                     info["CFBundleVersion"] as? String ?? "?")
        guard found == (identifier, version, "\(build)") else {
            throw Problem.wrongApp("\(found.0) \(found.1) (\(found.2)) instead of \(identifier) \(version) (\(build))")
        }
        // Every file against the seal, nested code included, and the signer against ours.
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(try staticCode(bundle), flags, requirement)
        guard status == errSecSuccess else { throw Problem.wrongSignature(status) }
    }

    /// Starts the bundle's program with `--version` and expects `answer` ("Typed Up 1.0.1 (120)").
    public static func probe(_ bundle: URL, executable: String, expecting answer: String, timeout: TimeInterval = 20) throws {
        let process = Process()
        process.executableURL = bundle.appendingPathComponent("Contents/MacOS/\(executable)")
        process.arguments = ["--version"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw Problem.doesNotStart("not started: \((error as NSError).domain)#\((error as NSError).code)")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        guard !process.isRunning else {
            process.terminate()
            throw Problem.doesNotStart("no answer in \(Int(timeout)) s")
        }
        let said = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0, said == answer else {
            throw Problem.doesNotStart("exit \(process.terminationStatus), said \"\(said.prefix(80))\"")
        }
    }

    /// Unpacks the archive into `folder` (made empty first) and returns the one app in it.
    public static func unpack(_ archive: URL, into folder: URL) throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw Problem.unpacking("no folder: \((error as NSError).domain)#\((error as NSError).code)")
        }
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", archive.path, folder.path]
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        do {
            try ditto.run()
        } catch {
            throw Problem.unpacking("ditto not started")
        }
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw Problem.unpacking("ditto: exit \(ditto.terminationStatus)") }
        let apps = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1 else { throw Problem.unpacking("\(apps.count) apps in the archive") }
        return apps[0]
    }
}

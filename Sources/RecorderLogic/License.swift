import Foundation
import CryptoKit

/// Where the app is sold, in one place. A copy with no product here is not sold at all: it has
/// no trial and no limits (`Standing.notSold`) — a release made before the store exists must not
/// lock people out with nowhere to buy.
public enum Store {
    /// The product's id at Gumroad (the store's page of the product → "Use your product ID to
    /// verify licenses through the API"). nil until the product is made.
    public static let productID: String? = nil
    /// Gumroad's own address for checking a key. No account or secret is needed to ask.
    public static let verifyAddress = URL(string: "https://api.gumroad.com/v2/licenses/verify")!
    /// Where "Buy" leads. The app's own address, which sends on to the store's page: every copy
    /// given out opens it for as long as it lives, and the store behind it may change.
    public static let buyPage = URL(string: "https://typedup.pages.dev/buy")!
    /// The free trial.
    public static let trialDays = 14
}

/// What the app keeps about its trial and its license (one record in its settings).
///
/// Sealed: the fields are hashed together with a value that is only in the program, so the
/// record cannot be edited by hand into a longer trial or a license. It is not a lock — whoever
/// deletes the record starts a new trial, and whoever takes the program apart finds the value —
/// it is what keeps honest use honest without a server of ours. A record that does not match its
/// seal counts as a trial that has ended.
public struct LicenseRecord: Codable, Equatable, Sendable {
    public var trialStartedAt: Date?
    /// The latest moment the app has seen, so that a clock set back does not bring the trial back.
    public var lastSeenAt: Date?
    public var key: String?
    public var activatedAt: Date?
    public var seal: String?

    public init(trialStartedAt: Date? = nil, lastSeenAt: Date? = nil, key: String? = nil,
                activatedAt: Date? = nil, seal: String? = nil) {
        self.trialStartedAt = trialStartedAt
        self.lastSeenAt = lastSeenAt
        self.key = key
        self.activatedAt = activatedAt
        self.seal = seal
    }
}

/// What the app may do today.
public enum Standing: Equatable, Sendable {
    /// This copy is not sold: built from source, or made before the store existed.
    case notSold
    /// The free trial; at least one day, at most `Store.trialDays`.
    case trial(daysLeft: Int)
    /// The trial is over and there is no license: new calls are not recorded. What is recorded
    /// already — audio, transcripts — stays and works.
    case trialEnded
    case licensed

    public var allowsRecording: Bool { self != .trialEnded }
}

public enum License {
    private static let salt = "typed-up/license/v1/6c1f0d53-0a8e-4f6e-9d0b-7a3b1c9e5f42"

    private static func seconds(_ date: Date?) -> String {
        date.map { String(Int64($0.timeIntervalSince1970)) } ?? "-"
    }

    /// The seal of a record as it stands (its own `seal` field left out).
    public static func seal(of record: LicenseRecord) -> String {
        let text = [salt, seconds(record.trialStartedAt), seconds(record.lastSeenAt),
                    record.key ?? "-", seconds(record.activatedAt)].joined(separator: "|")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func sealed(_ record: LicenseRecord) -> LicenseRecord {
        var record = record
        // Whole seconds: what is hashed is what a reader of the stored record gets back.
        record.trialStartedAt = record.trialStartedAt.map(wholeSeconds)
        record.lastSeenAt = record.lastSeenAt.map(wholeSeconds)
        record.activatedAt = record.activatedAt.map(wholeSeconds)
        record.seal = seal(of: record)
        return record
    }

    private static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: TimeInterval(Int64(date.timeIntervalSince1970)))
    }

    public static func isIntact(_ record: LicenseRecord) -> Bool {
        record.seal == seal(of: record)
    }

    /// The record after the app has looked at the clock: the trial starts at the first look, and
    /// the latest moment seen only ever moves forward. nil in → a new record.
    public static func seen(_ record: LicenseRecord?, now: Date) -> LicenseRecord {
        var record = record ?? LicenseRecord()
        // Only an empty record is a new one. Anything else has to match its seal — a record with
        // the seal taken off is an edited one, and is left as it is: it reads as "ended".
        guard record == LicenseRecord() || isIntact(record) else { return record }
        if record.trialStartedAt == nil { record.trialStartedAt = now }
        record.lastSeenAt = max(record.lastSeenAt ?? now, now)
        return sealed(record)
    }

    /// The record with a key the store has confirmed.
    public static func activated(_ record: LicenseRecord?, key: String, now: Date) -> LicenseRecord {
        var record = record ?? LicenseRecord()
        if !isIntact(record) { record = LicenseRecord() }   // a confirmed key makes a damaged record whole again
        record.key = key
        record.activatedAt = now
        record.lastSeenAt = max(record.lastSeenAt ?? now, now)
        return sealed(record)
    }

    /// `trial`: the trial's length in seconds.
    public static func standing(of record: LicenseRecord?, now: Date,
                                trial: TimeInterval = TimeInterval(Store.trialDays) * 86_400) -> Standing {
        // No record, or an empty one: a new install, the whole trial ahead.
        guard let record, record != LicenseRecord() else { return .trial(daysLeft: days(trial)) }
        guard isIntact(record) else { return .trialEnded }
        if record.key != nil { return .licensed }
        guard let started = record.trialStartedAt else { return .trial(daysLeft: days(trial)) }
        // The clock as the app has known it: never earlier than the latest moment it has seen.
        let today = max(now, record.lastSeenAt ?? now)
        let left = started.addingTimeInterval(trial).timeIntervalSince(today)
        return left > 0 ? .trial(daysLeft: days(left)) : .trialEnded
    }

    /// "3 days left" while anything of the third day from the end remains.
    private static func days(_ seconds: TimeInterval) -> Int {
        max(1, Int((seconds / 86_400).rounded(.up)))
    }

    /// What is typed or pasted, as the store knows it: no spaces around it or inside it.
    public static func tidy(_ key: String) -> String {
        key.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    /// "····7A1D" — enough to tell which purchase a key is, without showing it.
    public static func masked(_ key: String) -> String {
        "····" + key.suffix(4)
    }
}

/// Gumroad's answer to "is this a key of ours" (`POST /v2/licenses/verify`; the shapes are from
/// Gumroad's own code, `Api::V2::LicensesController`, and from asking the live address).
public enum StoreCheck {
    public enum Verdict: Equatable, Sendable {
        case valid
        /// The store does not know this key for this product.
        case unknownKey
        /// The seller switched the key off, or the purchase's access was taken back.
        case disabled
        /// The purchase was refunded or charged back.
        case refunded
        /// Not an answer about the key: a server error, a page that is not the store's. The text is for the log.
        case unexpected(String)
    }

    /// The request for a key. `count`: let the store count this as a use of the key (it does
    /// when a person activates; a dev check passes false).
    public static func request(productID: String, key: String, count: Bool = true,
                               address: URL = Store.verifyAddress) -> URLRequest {
        var request = URLRequest(url: address)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func field(_ name: String, _ value: String) -> String {
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }
        request.httpBody = Data([field("product_id", productID), field("license_key", key),
                                 field("increment_uses_count", count ? "true" : "false")].joined(separator: "&").utf8)
        return request
    }

    private struct Answer: Decodable {
        struct Purchase: Decodable {
            var refunded: Bool?
            var chargebacked: Bool?
        }
        var success: Bool
        var message: String?
        var purchase: Purchase?
    }

    public static func verdict(status: Int, body: Data) -> Verdict {
        guard let answer = try? JSONDecoder().decode(Answer.self, from: body) else {
            return .unexpected("HTTP \(status), not the store's answer")
        }
        if status == 200, answer.success {
            // (A purchase whose dispute was won comes with chargebacked false: it stands.)
            let undone = answer.purchase?.refunded == true || answer.purchase?.chargebacked == true
            return undone ? .refunded : .valid
        }
        if status == 404, !answer.success {
            // The store says which in English only; "disabled" and "expired" are its words.
            let message = (answer.message ?? "").lowercased()
            return message.contains("disabled") || message.contains("expired") ? .disabled : .unknownKey
        }
        return .unexpected("HTTP \(status): \((answer.message ?? "no message").prefix(120))")
    }
}

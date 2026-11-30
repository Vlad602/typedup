// Dev-only: checks of the trial and the license that need neither the app nor the store — the
// record and its seal, what the app may do on a given day (License), and how the store's answers
// are read (StoreCheck).
//
//   swift build -c release --product license-test
//   .build/release/license-test
import Foundation
import RecorderLogic

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures += 1 }
}

let day: TimeInterval = 86_400
let start = Date(timeIntervalSince1970: 1_800_000_000)
func at(_ days: Double) -> Date { start.addingTimeInterval(days * day) }

// 1. The trial counts down from the first look at the clock.
do {
    check(License.standing(of: nil, now: start) == .trial(daysLeft: 14), "no record yet → the whole trial ahead, 14 days")
    let record = License.seen(nil, now: start)
    check(record.trialStartedAt == start && License.isIntact(record), "the first look starts the trial and seals the record")
    check(License.standing(of: record, now: start) == .trial(daysLeft: 14), "day 1 → 14 days left")
    check(License.standing(of: record, now: at(0.99)) == .trial(daysLeft: 14)
            && License.standing(of: record, now: at(1.01)) == .trial(daysLeft: 13), "a day later → 13")
    check(License.standing(of: record, now: at(13.5)) == .trial(daysLeft: 1), "the last day → 1 day left, not 0")
    check(License.standing(of: record, now: at(13.999)) == .trial(daysLeft: 1)
            && License.standing(of: record, now: at(14)) == .trialEnded, "14 days to the second, then ended")
    check(License.standing(of: record, now: at(400)) == .trialEnded, "a year later → ended")
    check(Standing.trial(daysLeft: 1).allowsRecording && Standing.licensed.allowsRecording && Standing.notSold.allowsRecording
            && !Standing.trialEnded.allowsRecording, "only an ended trial stops new recordings")
    let later = License.seen(record, now: at(3))
    check(later.trialStartedAt == start && later.lastSeenAt == at(3) && License.isIntact(later),
          "later looks keep the start and move the latest moment seen")
    check(License.standing(of: record, now: at(2), trial: 3 * day) == .trial(daysLeft: 1), "a trial of another length counts the same way")
}

// 2. The clock set back does not bring the trial back.
do {
    var record = License.seen(nil, now: start)
    record = License.seen(record, now: at(13.5))
    check(License.standing(of: record, now: at(2)) == .trial(daysLeft: 1), "seen day 13.5, the clock now says day 2 → still 1 day left")
    record = License.seen(record, now: at(20))
    check(License.standing(of: record, now: at(1)) == .trialEnded, "seen day 20, the clock set back to day 1 → still ended")
    let back = License.seen(record, now: at(1))
    check(back.lastSeenAt == at(20), "a look at an earlier clock does not move the latest moment back")
}

// 3. The record cannot be edited into a longer trial or a license.
do {
    let record = License.seen(License.seen(nil, now: start), now: at(20))
    var longer = record
    longer.trialStartedAt = at(19)
    check(License.standing(of: longer, now: at(20)) == .trialEnded, "the start moved forward by hand → ended, not a new trial")
    var forged = record
    forged.key = "AAAAAAAA-BBBBBBBB-CCCCCCCC-DDDDDDDD"
    forged.activatedAt = at(20)
    check(License.standing(of: forged, now: at(20)) == .trialEnded, "a key written in by hand → not a license")
    var unsealed = longer
    unsealed.seal = nil
    check(License.standing(of: unsealed, now: at(20)) == .trialEnded, "the same with the seal taken off → ended")
    check(License.seen(unsealed, now: at(20)) == unsealed && License.seen(longer, now: at(20)) == longer,
          "… and a look at the clock does not seal an edited record")
    var forgotten = record
    forgotten.lastSeenAt = at(1)
    check(License.standing(of: forgotten, now: at(1)) == .trialEnded, "the latest moment seen moved back by hand → ended")
    check(License.standing(of: LicenseRecord(), now: at(20)) == .trial(daysLeft: 14),
          "an empty record is a new one (deleting the record starts a trial: there is no server to remember)")
    check(License.standing(of: LicenseRecord(seal: "unreadable"), now: start) == .trialEnded
            && License.standing(of: LicenseRecord(key: "AAAAAAAA-BBBBBBBB-CCCCCCCC-DDDDDDDD"), now: start) == .trialEnded,
          "a record that is there but is not ours (unreadable, or just a key typed in) → ended, not a new trial")
}

// 4. A key the store has confirmed.
do {
    let trial = License.seen(nil, now: start)
    let bought = License.activated(trial, key: "38B1460A-1F5A4A23-A6B2E1C2-7F3D9E10", now: at(5))
    check(License.standing(of: bought, now: at(5)) == .licensed && License.standing(of: bought, now: at(4000)) == .licensed,
          "a confirmed key → licensed, for good")
    check(bought.trialStartedAt == start && bought.activatedAt == at(5) && License.isIntact(bought), "… the record keeps when the trial began")
    let afterEnd = License.activated(License.seen(trial, now: at(30)), key: "K", now: at(30))
    check(License.standing(of: afterEnd, now: at(30)) == .licensed, "bought after the trial ended → licensed")
    let fresh = License.activated(nil, key: "K", now: start)
    check(License.standing(of: fresh, now: start) == .licensed, "a key entered on a Mac with no record → licensed")
    var damaged = trial
    damaged.trialStartedAt = at(3)
    let repaired = License.activated(damaged, key: "K", now: at(40))
    check(License.standing(of: repaired, now: at(40)) == .licensed && License.isIntact(repaired),
          "a confirmed key makes a damaged record whole again")
    check(License.seen(bought, now: at(9)).key == bought.key, "a look at the clock keeps the key")
    var other = bought
    other.key = "ANOTHER0-KEY00000-00000000-00000000"
    check(License.standing(of: other, now: at(9)) == .trialEnded, "the key swapped by hand → not a license")
}

// 5. The record survives being stored and read back.
do {
    let record = License.activated(License.seen(nil, now: Date(timeIntervalSince1970: 1_800_000_000.75)), key: "K", now: at(2.123456))
    let data = try! JSONEncoder().encode(record)
    let back = try! JSONDecoder().decode(LicenseRecord.self, from: data)
    check(back == record && License.isIntact(back), "stored and read back, the record still matches its seal (times are whole seconds)")
}

// 6. What is typed.
do {
    check(License.tidy("  38B1460A-1F5A4A23-\nA6B2E1C2-7F3D9E10 \t") == "38B1460A-1F5A4A23-A6B2E1C2-7F3D9E10",
          "spaces and line breaks around and inside a pasted key are dropped")
    check(License.masked("38B1460A-1F5A4A23-A6B2E1C2-7F3D9E10") == "····9E10", "a key is shown by its last four characters only")
}

// 7. The request to the store.
do {
    let request = StoreCheck.request(productID: "abc==", key: "38B1460A-1F5A4A23 &x=1")
    let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
    check(request.httpMethod == "POST" && request.url?.absoluteString == "https://api.gumroad.com/v2/licenses/verify",
          "the key is sent to the store's own address, by POST")
    check(body == "product_id=abc%3D%3D&license_key=38B1460A-1F5A4A23%20%26x%3D1&increment_uses_count=true",
          "the product and the key go in the body, encoded; the store counts the use")
    let quiet = StoreCheck.request(productID: "p", key: "k", count: false)
    check(String(data: quiet.httpBody ?? Data(), encoding: .utf8)?.hasSuffix("increment_uses_count=false") == true,
          "a dev check does not count as a use")
}

// 8. The store's answers (shapes from Gumroad's code and from the live address).
do {
    func verdict(_ status: Int, _ json: String) -> StoreCheck.Verdict { StoreCheck.verdict(status: status, body: Data(json.utf8)) }
    let sale = #"{"success":true,"uses":1,"purchase":{"seller_id":"s","product_id":"p","product_name":"Typed Up","email":"a@b.c","price":2900,"currency":"usd","quantity":1,"order_number":1,"sale_id":"x","license_key":"38B1460A-1F5A4A23-A6B2E1C2-7F3D9E10","is_multiseat_license":false,"refunded":false,"disputed":false,"dispute_won":false,"id":"x","created_at":"2026-11-11T10:00:00Z","variants":"","custom_fields":[],"chargebacked":false}}"#
    check(verdict(200, sale) == .valid, "a sale that stands → valid")
    check(verdict(200, sale.replacingOccurrences(of: #""refunded":false"#, with: #""refunded":true"#)) == .refunded, "refunded → not valid")
    check(verdict(200, sale.replacingOccurrences(of: #""chargebacked":false"#, with: #""chargebacked":true"#)) == .refunded,
          "charged back → not valid")
    check(verdict(200, sale.replacingOccurrences(of: #""disputed":false,"dispute_won":false"#, with: #""disputed":true,"dispute_won":true"#)) == .valid,
          "a dispute that was won (chargebacked stays false) → valid")
    check(verdict(200, #"{"success":true,"uses":3,"purchase":{"test":true,"refunded":false,"chargebacked":false}}"#) == .valid,
          "the seller's own test purchase → valid")
    check(verdict(200, #"{"success":true,"uses":0,"imported_customer":{"email":"a@b.c"}}"#) == .valid, "an imported customer, no purchase → valid")
    check(verdict(200, #"{"success":true,"uses":2,"purchase":{"subscription_ended_at":null}}"#) == .valid, "no refund fields at all → valid")
    check(verdict(404, #"{"success":false,"message":"That license does not exist for the provided product."}"#) == .unknownKey,
          "the store does not know the key → unknown key")
    check(verdict(404, #"{"success":false,"message":"This license key has been disabled."}"#) == .disabled, "switched off by the seller → disabled")
    check(verdict(404, #"{"success":false,"message":"Access to the purchase associated with this license has expired."}"#) == .disabled,
          "access taken back → disabled")
    for (status, body) in [(500, #"{"success":false,"message":"The 'product_id' parameter is required to verify the license for this product."}"#),
                           (400, #"{"success":false,"message":"The 'license_key' parameter must be a string."}"#),
                           (502, "<html>Bad Gateway</html>"), (200, "<html>Sign in to Wi-Fi</html>"), (200, ""),
                           (200, #"{"success":false}"#), (404, "Not Found"), (429, #"{"success":false,"message":"Too many requests"}"#)] {
        if case .unexpected = verdict(status, body) {
            check(true, "HTTP \(status) \(body.prefix(34))… → not an answer about the key")
        } else {
            check(false, "HTTP \(status) \(body.prefix(34))… → not an answer about the key")
        }
    }
}

print(failures == 0 ? "\nall checks passed" : "\n\(failures) check(s) FAILED")
exit(failures == 0 ? 0 : 1)

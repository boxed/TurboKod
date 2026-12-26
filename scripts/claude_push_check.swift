// Drives the native app's `ClaudePush` (cut out of app/swift/TurboKod.swift
// by scripts/claude_push_check.sh) with a made-up key, phones and Claude
// sessions, and checks the APNs requests it makes: none leave the machine.
import CryptoKit
import Foundation

enum Handoff { static let hostname = "test-mac" }

/// Every request, caught, answered 200.
final class Catch: URLProtocol {
    static var seen: [(url: String, headers: [String: String], body: [String: Any])] = []
    static let lock = NSLock()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            stream.close()
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        Catch.lock.withLock {
            Catch.seen.append((request.url!.absoluteString, request.allHTTPHeaderFields ?? [:], body))
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
                                                              httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { failures += 1; print("FAIL line \(line): \(what)") }
}
func takeRequests() -> [(url: String, headers: [String: String], body: [String: Any])] {
    Thread.sleep(forTimeInterval: 0.3)
    return Catch.lock.withLock { defer { Catch.seen = [] }; return Catch.seen }
}
func aps(_ r: (url: String, headers: [String: String], body: [String: Any])) -> [String: Any] {
    r.body["aps"] as? [String: Any] ?? [:]
}

let home = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: home + "/remote", withIntermediateDirectories: true)
let key = P256.Signing.PrivateKey()
try key.pemRepresentation.write(toFile: home + "/AuthKey_K1.p8", atomically: true, encoding: .utf8)
try #"{"team_id": "TEAM1", "key_id": "K1", "key": "\#(home)/AuthKey_K1.p8"}"#
    .write(toFile: home + "/apns.json", atomically: true, encoding: .utf8)
func phones(activity: String) throws {
    try #"{"phones": [{"phone": "P", "device": "dev1", "start": "start1", "activity": "\#(activity)", "env": "sandbox", "topic": "net.example.app"}]}"#
        .write(toFile: home + "/remote/push.json", atomically: true, encoding: .utf8)
    // The file's mtime has a resolution of a second here and there.
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 1...1000))],
                                          ofItemAtPath: home + "/remote/push.json")
}
try phones(activity: "")

let config = URLSessionConfiguration.ephemeral
config.protocolClasses = [Catch.self]
let push = ClaudePush(configDirectory: home, configuration: config)
var sessions: [[String: String]] = []
var chats: [[String: String]] = []
var projects: [[String: Any]] = []
var keychain: [String: Bool] = ["locked": false, "known": true, "login_locked": false]
func answer(_ request: String) -> Data? {
    let op = (try? JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any])?["op"] as? String
    let result: Any = op == "keychain" ? keychain : op == "projects" ? projects : op == "chats" ? chats : sessions
    return try? JSONSerialization.data(withJSONObject: ["id": 0, "ok": true, "result": result])
}
func tick() { push.tick(ask: answer) }
func session(_ name: String, _ claude: String) -> [String: String] {
    ["root": "/p/" + name, "name": name, "group": "", "session": name + "-claude", "claude": claude]
}

// Already waiting when the app starts: no alert, but the activity starts.
sessions = [session("alpha", "blocked")]
tick()
var r = takeRequests()
check(r.count == 1, "one request at start, got \(r.count)")
check(r.first?.url == "https://api.sandbox.push.apple.com/3/device/start1", "push-to-start token: \(r.first?.url ?? "")")
check(r.first?.headers["apns-push-type"] == "liveactivity", "liveactivity type")
check(r.first?.headers["apns-topic"] == "net.example.app.push-type.liveactivity", "liveactivity topic")
check(aps(r[0])["event"] as? String == "start", "start event")
check(aps(r[0])["attributes-type"] as? String == "ClaudeAttributes", "attributes type")
check((aps(r[0])["content-state"] as? [String: Any])?["waiting"] as? Int == 1, "one waiting")
// The provider token: ES256 over header.claims, by the key.
if let auth = r.first?.headers["Authorization"], auth.hasPrefix("bearer ") {
    let parts = auth.dropFirst(7).split(separator: ".").map(String.init)
    func unb64(_ text: String) -> Data? {
        var t = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }
    check(parts.count == 3, "three JWT parts")
    let head = (try? JSONSerialization.jsonObject(with: unb64(parts[0]) ?? Data())) as? [String: String]
    check(head == ["alg": "ES256", "kid": "K1"], "JWT header \(String(describing: head))")
    let claims = (try? JSONSerialization.jsonObject(with: unb64(parts[1]) ?? Data())) as? [String: Any]
    check(claims?["iss"] as? String == "TEAM1", "JWT issuer")
    let sig = unb64(parts[2]).flatMap { try? P256.Signing.ECDSASignature(rawRepresentation: $0) }
    check(sig.map { key.publicKey.isValidSignature($0, for: Data("\(parts[0]).\(parts[1])".utf8)) } ?? false,
          "JWT signature verifies")
} else {
    check(false, "bearer token: \(r.first?.headers ?? [:])")
}

// Nothing changed: nothing sent.
tick()
check(takeRequests().isEmpty, "quiet while nothing changes")

// A second session starts waiting: an alert, and (no activity token yet,
// one already started) no second start.
sessions.append(session("beta", "blocked"))
tick()
r = takeRequests()
let alerts = r.filter { $0.headers["apns-push-type"] == "alert" }
check(alerts.count == 1, "one alert, got \(alerts.count)")
check(alerts.first?.url.hasSuffix("/dev1") == true, "alert to the device token")
check(alerts.first?.headers["apns-topic"] == "net.example.app", "alert topic")
let alert = aps(alerts.first ?? ("", [:], [:]))["alert"] as? [String: String]
check(alert?["body"] == "beta", "alert body: \(String(describing: alert))")
check(r.count == 1, "no second start: \(r.count) requests")

// The phone registered its activity's token: updates go there.
try phones(activity: "act1")
sessions[0]["claude"] = "working"
tick()
r = takeRequests()
check(r.count == 1 && r[0].url.hasSuffix("/act1") && aps(r[0])["event"] as? String == "update",
      "update to the activity: \(r.map(\.url))")

// Nothing waits any more: the activity ends, and isn't updated after.
sessions = []
tick()
r = takeRequests()
check(r.count == 1 && aps(r[0])["event"] as? String == "end", "end: \(r.map { aps($0)["event"] ?? "" })")
sessions = [session("gamma", "blocked")]
tick()
r = takeRequests()
check(r.contains { $0.url.hasSuffix("/start1") && aps($0)["event"] as? String == "start" },
      "started again, not the ended one updated: \(r.map(\.url))")
check(!r.contains { $0.url.hasSuffix("/act1") }, "nothing to the ended activity")

// The keychain locks: one alert, which the phone opens on this Mac's unlock.
_ = takeRequests()
// The keybag alone locks at every screen lock: the phone shows it, no alert.
keychain["locked"] = true
tick()
check(takeRequests().isEmpty, "nothing for a screen lock")
keychain["login_locked"] = true
tick()
r = takeRequests()
check(r.count == 1, "one request for the lock, got \(r.count)")
check(r.first?.url.hasSuffix("/dev1") == true && r.first?.headers["apns-push-type"] == "alert",
      "an alert to the device: \(r.map(\.url))")
check(r.first?.body["kind"] as? String == "keychain", "kind: \(r.first?.body ?? [:])")
check(r.first?.body["host"] as? String == "test-mac", "host: \(r.first?.body ?? [:])")
check(aps(r.first ?? ("", [:], [:]))["thread-id"] as? String == "keychain", "keychain thread")
tick()
check(takeRequests().isEmpty, "told once per lock")
keychain["locked"] = false
keychain["login_locked"] = false
tick()
check(takeRequests().isEmpty, "nothing on unlocking")
keychain["known"] = false
keychain["locked"] = true
keychain["login_locked"] = true
tick()
check(takeRequests().isEmpty, "nothing while macOS won't say")
keychain["known"] = true
tick()
check(takeRequests().count == 1, "locked again: told again")

// Locked when the app starts: told, unlike Claude already waiting.
let fresh = ClaudePush(configDirectory: home, configuration: config)
fresh.tick(ask: answer)
r = takeRequests()
check(r.contains { $0.body["kind"] as? String == "keychain" }, "locked at the first look is told")

// The projects and their bells, for the widget: pushed silently once
// they've settled, and only then.
keychain["locked"] = false
keychain["login_locked"] = false
sessions = []
func project(_ root: String, group: String? = nil, unseen: Int = 0, claude: String = "none") -> [String: Any] {
    ["root": root, "name": (root as NSString).lastPathComponent, "group": group ?? root, "unseen": unseen, "dirty": true,
     "claude": claude]
}
func settle() { for _ in 0..<ClaudePush.projectsSettle { tick() } }
settle()
_ = takeRequests()
projects = [project("/p/alpha"), project("/p/beta.tasks/fix", group: "/p/beta", unseen: 2)]
tick()
check(takeRequests().isEmpty, "not before the projects settle")
settle()
r = takeRequests()
check(r.count == 1, "one push for the projects, got \(r.count)")
check(r.first?.url.hasSuffix("/dev1") == true && r.first?.headers["apns-push-type"] == "background", "a background push")
check(r.first?.headers["apns-priority"] == "5", "background pushes have priority 5")
check(r.first.map { NSDictionary(dictionary: aps($0)) } == ["content-available": 1], "nothing shown: \(r.first?.body ?? [:])")
check(r.first?.body["host"] as? String == "test-mac", "host")
check(r.first?.body["projects"] as? NSArray == [
    ["root": "/p/alpha"], ["root": "/p/beta.tasks/fix", "group": "/p/beta", "bell": true],
] as NSArray, "projects: \(r.first?.body ?? [:])")
projects[0]["dirty"] = false
settle()
check(takeRequests().isEmpty, "quiet while no bell or project changes")
// A bell seen at once isn't told.
projects[0]["unseen"] = 1
tick()
projects[0]["unseen"] = 0
settle()
check(takeRequests().isEmpty, "a bell that came and went")
// Claude's alert carries the projects, so no silent push follows.
projects[0]["unseen"] = 1
sessions = [session("alpha", "blocked")]
settle()
r = takeRequests().filter { $0.headers["apns-push-type"] != "liveactivity" }
check(r.count == 1 && r[0].headers["apns-push-type"] == "alert", "only the alert: \(r.map(\.headers))")
check((r.first?.body["projects"] as? [[String: Any]])?.first?["bell"] as? Bool == true, "the alert has the bell")
check(aps(r.first ?? ("", [:], [:]))["content-available"] as? Int == 1, "the alert wakes the app")
// Claude working is told too, but only once it's been at it for a while.
sessions = []
projects[0]["unseen"] = 0
settle()
_ = takeRequests()
projects[1]["claude"] = "working"
settle()
check(takeRequests().isEmpty, "Claude working isn't told at once")
for _ in 0..<ClaudePush.workingSettle { tick() }
r = takeRequests()
check(r.count == 1 && r[0].headers["apns-push-type"] == "background", "one push for Claude working, got \(r.count)")
check((r.first?.body["projects"] as? [[String: Any]])?.last?["working"] as? Bool == true, "working: \(r.first?.body ?? [:])")
// Claude starting and stopping doesn't hold up a bell elsewhere.
projects[0]["unseen"] = 1
for look in 0..<ClaudePush.projectsSettle {
    projects[1]["claude"] = look % 2 == 0 ? "idle" : "working"
    tick()
}
r = takeRequests()
check(r.count == 1 && (r[0].body["projects"] as? [[String: Any]])?.first?["bell"] as? Bool == true,
      "the bell while Claude starts and stops, got \(r.count)")
// Claude needing the user is told as soon as a bell is, and so is its end.
projects[1]["claude"] = "blocked"
settle()
r = takeRequests()
check(r.count == 1 && (r[0].body["projects"] as? [[String: Any]])?.last?["blocked"] as? Bool == true,
      "Claude needing the user, got \(r.count)")
projects[1]["claude"] = "working"
settle()
r = takeRequests()
check(r.count == 1 && (r[0].body["projects"] as? [[String: Any]])?.last?["blocked"] == nil,
      "Claude going on, got \(r.count)")
// Too many for a push: the ones with something to show stay.
projects = (0..<100).map { project("/Users/someone/Projects/a-long-project-name-\($0)", unseen: $0 == 99 ? 1 : 0,
                                  claude: $0 == 98 ? "working" : $0 == 97 ? "blocked" : "none") }
settle()
r = takeRequests()
let body = (try? JSONSerialization.data(withJSONObject: r.first?.body ?? [:])) ?? Data()
let kept = r.first?.body["projects"] as? [[String: Any]] ?? []
check(body.count <= 4096 && kept.count > 20, "fits a push: \(body.count) bytes, \(kept.count) projects")
check(kept.last?["bell"] as? Bool == true, "the bell is kept")
check(kept.contains { $0["working"] as? Bool == true }, "Claude working is kept")
check(kept.contains { $0["blocked"] as? Bool == true }, "Claude needing the user is kept")

// A chat that needs the user is told like a terminal, once.
sessions = []
settle()
_ = takeRequests()
chats = [["root": "/p/alpha", "name": "alpha", "group": "", "dir": "/c/1", "claude": "blocked"]]
settle()
r = takeRequests().filter { $0.headers["apns-push-type"] == "alert" }
check(r.count == 1, "one alert for a chat, got \(r.count)")
settle()
check(takeRequests().allSatisfy { $0.headers["apns-push-type"] != "alert" }, "told once")

print(failures == 0 ? "claude_push_check: OK" : "claude_push_check: \(failures) failed")
exit(failures == 0 ? 0 : 1)

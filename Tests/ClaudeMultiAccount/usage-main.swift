import Foundation

let root = ClaudeEnvironment.parent
let executable = ClaudeEnvironment.flag("--chat-claude")!
var time = ISO8601DateFormatter().date(from: "2026-12-11T16:00:00Z")!
let service = ClaudeAccountUsage(now: { time })
let ids = (0..<5).map { _ in UUID() }
let a = ids[0], b = ids[1]
func path(_ id: UUID) -> String { root + "/" + id.uuidString }
func calls(_ id: UUID) -> Int {
    (try? String(contentsOfFile: path(id) + "/usage-calls", encoding: .utf8).split(separator: "\n").count) ?? 0
}
func signIn(_ id: UUID) {
    service.signedIn(id) {
        precondition(!Thread.isMainThread)
        return ClaudeEnvironment(root: path(id), cwd: path(id), fingerprint: Data(), executable: executable)
    }
}
func waitForUsage() {
    let limit = Date().addingTimeInterval(19)
    while ids.contains(where: { service.snapshot(for: $0).isLoading }) {
        precondition(Date() < limit)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}
let sample = try String(contentsOfFile: "Tests/ClaudeMultiAccount/usage-2.1.346.txt", encoding: .utf8)
let iso = ISO8601DateFormatter()
let pro = try String(contentsOfFile: "Tests/ClaudeMultiAccount/usage-2.1.346-pro.txt", encoding: .utf8)
let expectedPro = [
    ClaudeUsageWindow(name: "session", usedPercent: 55, resetAt: iso.date(from: "2026-12-16T17:00:00Z")!, sourceTimeZone: "Asia/Taipei"),
    ClaudeUsageWindow(name: "week (all models)", usedPercent: 14, resetAt: iso.date(from: "2026-12-18T20:00:00Z")!, sourceTimeZone: "Asia/Taipei")
]
precondition(ClaudeUsageWindow.parse(pro, now: time) == expectedPro)
precondition(ClaudeUsageWindow.parse("unexpected\n" + pro, now: time) == nil)
let windows = ClaudeUsageWindow.parse(sample, now: time)!
precondition(windows == [
    ClaudeUsageWindow(name: "session", usedPercent: 0, resetAt: nil, sourceTimeZone: nil),
    ClaudeUsageWindow(name: "week (all models)", usedPercent: 10,
                      resetAt: iso.date(from: "2026-12-18T20:00:00Z")!, sourceTimeZone: "Asia/Taipei")
])
precondition(ClaudeUsageWindow.parse(sample, now: windows[1].resetAt!) == nil)
let newYear = ClaudeUsageWindow.parse("Current week (all models): 1% used · resets Jan 3 at 3pm (Asia/Taipei)",
                                      now: iso.date(from: "2026-12-31T00:00:00Z")!)!
precondition(newYear[0].resetAt == iso.date(from: "2027-01-03T07:00:00Z")!)
let partial = ClaudeUsageWindow.parse("Current session: 82% remaining", now: time)!
precondition(partial[0].usedPercent == 18 && partial[0].resetAt == nil)
print("PASS 2.1.346 Pro session 0% unknown, week 10% Asia/Taipei 2026-12-18T20:00:00Z, stale reset rejected, new year, remaining")
let output = """
Current session: 94% used · 3h 2m of 5h · resets Dec 12 at 2:40am (Asia/Taipei)
Current week (all models): 44% remaining · day 7 of 7 · resets Dec 12 at 3am (Asia/Taipei)
"""
precondition(ClaudeUsageWindow.parse(output + "\nApproximate · sessions on this machine only · shares overlap", now: time)?.count == 2)
for bad in ["Model says:\n" + output, output + "\n" + output, "Current session: 101% used",
            output.replacingOccurrences(of: "Asia/Taipei", with: "Invalid/Zone")] {
    precondition(ClaudeUsageWindow.parse(bad, now: time) == nil)
}
for id in ids {
    try FileManager.default.createDirectory(atPath: path(id), withIntermediateDirectories: false)
    try (id == b ? output.replacingOccurrences(of: "3am", with: "12:06am") : output).write(toFile: path(id) + "/usage-output", atomically: true, encoding: .utf8)
    if id == ids[2] || id == ids[3] {
        let body = id == ids[2] ? pro : pro.components(separatedBy: "\n").dropFirst(2).joined(separator: "\n")
        try body.write(toFile: path(id) + "/usage-output", atomically: true, encoding: .utf8)
        if id == ids[3] { try pro.components(separatedBy: "\n")[0].write(toFile: path(id) + "/usage-warning", atomically: true, encoding: .utf8) }
    }
    signIn(id)
    for _ in 0..<10 { service.refresh(id) }
}
waitForUsage()
for id in [ids[2], ids[3]] { precondition(service.snapshot(for: id).windows == expectedPro) }
print("PASS Pro 55/14 Taipei resets, warnings stdout/stderr, contribution percentages ignored")
var active = 0, peak = 0
for event in try String(contentsOfFile: root + "/events", encoding: .utf8).split(separator: "\n") {
    active += event == "+" ? 1 : -1
    peak = max(active, peak)
}
precondition(active == 0 && peak == 2)
let first = service.snapshot(for: a)
precondition(!first.isStale && first.windows.map(\.usedPercent) == [94, 56])
precondition(first.windows.first?.resetAt == time.addingTimeInterval(9600))
precondition(first.windows.first?.sourceTimeZone == "Asia/Taipei")
precondition(UsageLog.pools.count == 10)
precondition(UsageLog.pools.allSatisfy { $0.hasPrefix("Claude 帳號 · ") })
time.addTimeInterval(29)
service.refresh(a, manual: true)
service.refreshAll()
precondition(ids.allSatisfy { calls($0) == 1 && !service.snapshot(for: $0).isLoading })
time.addTimeInterval(1)
try "".write(toFile: path(a) + "/usage-slow", atomically: true, encoding: .utf8)
let started = ProcessInfo.processInfo.systemUptime
service.refresh(a, manual: true)
waitForUsage()
let elapsed = ProcessInfo.processInfo.systemUptime - started
precondition(elapsed >= 14.9 && elapsed < 19)
precondition(calls(a) == 2 && service.snapshot(for: a).isStale && !service.snapshot(for: b).isStale)
precondition(service.snapshot(for: a).readAt == first.readAt)
precondition(service.snapshot(for: a).windows == first.windows && service.snapshot(for: a).error != nil)
print("PASS official UTC/direction, history, merge, peak=2, manual 30s, timeout 15s A only")
try FileManager.default.moveItem(atPath: path(a) + "/usage-slow", toPath: path(a) + "/slow-backup")
try FileManager.default.moveItem(atPath: path(a) + "/usage-output", toPath: path(a) + "/output-backup")
time.addTimeInterval(269)
service.refresh(b)
precondition(!service.snapshot(for: b).isLoading && calls(b) == 1)
time.addTimeInterval(1)
service.refresh(b)
waitForUsage()
precondition(calls(b) == 2)
time.addTimeInterval(60)
service.refresh(b)
waitForUsage()
precondition(calls(b) == 3 && service.snapshot(for: b).isStale)
service.refresh(b)
precondition(!service.snapshot(for: b).isLoading)
print("PASS reset overrides TTL once")
time.addTimeInterval(-330)
for delay in [300, 600, 1200, 1800, 1800] {
    let n = calls(a)
    time.addTimeInterval(Double(delay - 1))
    service.refresh(a)
    precondition(!service.snapshot(for: a).isLoading)
    time.addTimeInterval(1)
    service.refresh(a)
    waitForUsage()
    precondition(calls(a) == n + 1 && service.snapshot(for: a).error == "無法取得")
}
try output.write(toFile: path(a) + "/usage-output", atomically: true, encoding: .utf8)
let beforeRetry = calls(a)
time.addTimeInterval(29)
service.refresh(a, manual: true)
precondition(!service.snapshot(for: a).isLoading)
time.addTimeInterval(1)
service.refresh(a)
precondition(!service.snapshot(for: a).isLoading)
service.refresh(a, manual: true)
waitForUsage()
precondition(calls(a) == beforeRetry + 1 && service.snapshot(for: a).readAt == time)
precondition(!service.snapshot(for: a).isStale && service.snapshot(for: a).error == nil)
try FileManager.default.moveItem(atPath: path(a) + "/usage-output", toPath: path(a) + "/retry-backup")
print("PASS cached stale windows, manual retry at 30s during automatic backoff")
service.invalidate(a)
precondition(service.snapshot(for: a).windows.isEmpty)
signIn(a)
waitForUsage()
precondition(service.snapshot(for: a).windows.isEmpty && service.snapshot(for: a).error == "無法取得")
let old = service.beginDefault()
service.invalidate(nil)
old(first.windows)
precondition(service.snapshot(for: nil).windows.isEmpty)
print("PASS TTL 300s, cost only, backoff 5/10/20/30/30, logout and generation")

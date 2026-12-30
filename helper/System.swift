import AppKit
import IOKit.ps
import IOKit.pwr_mgt

struct ProcessRow {
    let pid: pid_t
    let parent: pid_t
    let uid: uid_t
    let startedAt: Date
    let path: String

    var appPath: String? {
        path.range(of: ".app/").map { String(path[..<$0.lowerBound]) + ".app" }
    }

    var name: String {
        let last = ((appPath ?? path) as NSString).lastPathComponent
        return appPath == nil ? last : (last as NSString).deletingPathExtension
    }

    init?(pid: pid_t) {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&query, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        self.pid = pid
        parent = info.kp_eproc.e_ppid
        uid = info.kp_eproc.e_ucred.cr_uid
        let start = info.kp_proc.p_starttime
        startedAt = Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1e6)
        var buffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            path = String(cString: buffer)
        } else {
            path = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    /// The processes above this one, closest first, without launchd.
    var ancestors: [ProcessRow] {
        var rows: [ProcessRow] = []
        var next = parent
        while next > 1, rows.count < 64, let row = ProcessRow(pid: next) {
            rows.append(row)
            next = row.parent
        }
        return rows
    }
}

struct Blocker {
    enum Stop { case coffee, caffeinate, app, process }

    let id: String
    let name: String
    let holder: String
    let holderPID: pid_t
    let isSystem: Bool
    let isCaffeinate: Bool
    let summary: String
    let detail: String
    let stop: Stop?
    let target: ProcessRow?
}

private let displayTypes: Set = ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion", "UserIsActive"]
private let systemTypes: Set = ["PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion"]
private let wrappers = Set(
    "sh bash zsh fish dash ksh csh tcsh login sudo doas su env nohup nice time timeout xargs script caffeinate"
        .split(separator: " ").map(String.init))

private func isSystemService(_ path: String) -> Bool {
    if path.hasPrefix("/System/Applications/") || path.hasPrefix("/System/Cryptexes/App/System/Applications/") { return false }
    return ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/"].contains { path.hasPrefix($0) }
}

private func singleLine(_ text: String) -> String {
    String(text.map { $0.isNewline ? " " : $0 }.prefix(200))
}

func readBlockers(now: Date = Date()) throws -> [Blocker] {
    var copied: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&copied) == kIOReturnSuccess else {
        throw CoffeeError("Couldn't read what keeps your Mac awake")
    }
    let byProcess = copied?.takeRetainedValue() as? [NSNumber: [[String: Any]]] ?? [:]
    var grouped: [String: [[String: Any]]] = [:]
    for (pid, assertions) in byProcess {
        for assertion in assertions {
            let type = assertion["AssertionTrueType"] as? String ?? assertion["AssertType"] as? String ?? ""
            guard assertion["AssertLevel"] as? Int ?? 0 > 0, displayTypes.union(systemTypes).contains(type) else { continue }
            let owner = assertion["AssertionOnBehalfOfPID"] as? Int32 ?? pid.int32Value
            grouped["\(pid.int32Value)-\(owner)", default: []].append(assertion)
        }
    }

    let blockers = grouped.map { key, assertions -> Blocker in
        let pids = key.split(separator: "-").map { pid_t($0)! }
        let holder = ProcessRow(pid: pids[0])
        let holderName = holder?.name ?? assertions[0]["Process Name"] as? String ?? "PID \(pids[0])"
        let isCoffee = pids[0] == getpid()
        let isCaffeinate = holder?.path == "/usr/bin/caffeinate"
        let launchedBy = isCaffeinate ? holder?.ancestors ?? [] : []
        let owner = isCaffeinate
            ? launchedBy.first { !wrappers.contains($0.name) } ?? launchedBy.first ?? holder
            : ProcessRow(pid: pids[1]) ?? holder
        let isSystem = pids[0] == pids[1] && ["powerd", "WindowServer"].contains(holderName)

        var stop: Blocker.Stop?
        var target = isCaffeinate ? holder : owner
        if isCoffee {
            stop = .coffee
        } else if !isSystem, let process = target, process.uid == getuid(), !process.path.contains("/Switchblade.app/") {
            if isCaffeinate {
                stop = .caffeinate
            } else if !isSystemService(process.path) {
                let family = [process] + process.ancestors.prefix { $0.appPath == process.appPath }
                if process.appPath != nil, let main = family.last(where: { NSRunningApplication(processIdentifier: $0.pid) != nil }) {
                    target = main
                    stop = .app
                } else {
                    stop = .process
                }
            }
        }

        let types = assertions.map { $0["AssertionTrueType"] as? String ?? $0["AssertType"] as? String ?? "" }
        let display = types.contains { displayTypes.contains($0) }
        let system = types.contains { systemTypes.contains($0) }
        let keeps = display && system ? "Display and system" : display ? "Display" : "System"
        let since = assertions.compactMap { $0["AssertStartWhen"] as? Date }.min() ?? now
        let ends = assertions.map { assertion -> Date? in
            guard let left = assertion["AssertTimeoutTimeLeft"] as? Double else { return nil }
            return (assertion["AssertTimeoutUpdateTime"] as? Date ?? now).addingTimeInterval(left)
        }
        let expiry = ends.contains { $0 == nil }
            ? "No time limit"
            : "In " + formatDuration(Int(ends.compactMap { $0 }.max()!.timeIntervalSince(now)))
        let name = isCoffee ? "Coffee" : owner?.name ?? holderName
        var reasons: [String] = []
        for reason in assertions.compactMap({ $0["AssertName"] as? String }) where !reasons.contains(reason) { reasons.append(reason) }

        var rows = [("Keeps awake", keeps)]
        rows += reasons.prefix(4).map { ("Reason", $0) }
        rows += [("Held for", formatDuration(Int(now.timeIntervalSince(since)))), ("Expires", expiry)]
        if isCaffeinate {
            rows.append(("Started by", launchedBy.isEmpty ? "Unknown" : launchedBy.map(\.name).joined(separator: " ← ")))
        }
        if name != holderName, !isCoffee { rows.append(("Held through", holderName)) }
        rows.append(("PID", String(pids[0])))
        if let path = owner?.path { rows.append(("Path", path)) }

        return Blocker(
            id: "\(key)-\(Int(holder?.startedAt.timeIntervalSince1970 ?? 0))",
            name: name, holder: holderName, holderPID: pids[0], isSystem: isSystem, isCaffeinate: isCaffeinate,
            summary: keeps,
            detail: rows.map { "\($0.0): \(singleLine($0.1))" }.joined(separator: "\n"),
            stop: stop, target: target)
    }
    return blockers.sorted {
        if ($0.stop == .coffee) != ($1.stop == .coffee) { return $0.stop == .coffee }
        let order = $0.name.localizedCaseInsensitiveCompare($1.name)
        return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
    }
}

func stopBlocker(_ blocker: Blocker) throws -> String {
    guard let stop = blocker.stop, stop != .coffee, let target = blocker.target else {
        throw CoffeeError("Coffee can't stop \(blocker.name)")
    }
    guard let current = ProcessRow(pid: target.pid), current.startedAt == target.startedAt else {
        return "\(target.name) has already stopped"
    }
    if stop == .app, let app = NSRunningApplication(processIdentifier: target.pid) {
        guard app.terminate() else { throw CoffeeError("\(target.name) can't quit right now") }
        return "Asked \(target.name) to quit"
    }
    guard kill(target.pid, SIGTERM) == 0 || errno == ESRCH else { throw CoffeeError("Couldn't stop \(target.name)") }
    return "Stopped \(target.name)"
}

func readPower() -> (percent: Int?, onPower: Bool) {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return (nil, true) }
    let onPower = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? != kIOPMBatteryPowerKey
    let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
    for source in sources {
        guard let details = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
            details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
            let level = details[kIOPSCurrentCapacityKey] as? Int, let full = details[kIOPSMaxCapacityKey] as? Int, full > 0
        else { continue }
        return (level * 100 / full, onPower)
    }
    return (nil, onPower)
}

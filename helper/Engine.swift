import AppKit
import IOKit.pwr_mgt

struct Session: Codable {
    let id: UUID
    let reason: Reason
    let startedAt: Date
    let options: Options
}

private struct Saved: Codable {
    var options = Options()
    var schedules: [Schedule] = []
    var session: Session?
    var bootedAt: Date?
}

private func bootTime() -> Date {
    var time = timeval()
    var size = MemoryLayout<timeval>.stride
    sysctlbyname("kern.boottime", &time, &size, nil, 0)
    return Date(timeIntervalSince1970: Double(time.tv_sec))
}

@MainActor
final class Engine {
    private(set) var options = Options()
    private(set) var schedules: [Schedule] = []
    private(set) var session: Session?
    var onChange: () -> Void = {}

    private let file: URL
    private var assertions: [IOPMAssertionID] = []
    private var displayAssertion: IOPMAssertionID?
    private var endTimer: DispatchSourceTimer?
    private var exitSource: DispatchSourceProcess?
    private var tickTimer: Timer?
    private var locked = false
    private var wasOnPower = readPower().onPower

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        file = directory.appendingPathComponent("state.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let saved: Saved
        do {
            saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file))
        } catch {
            // Keep the unreadable file, so a later save can't erase the user's schedules.
            let backup = directory.appendingPathComponent("state-unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try FileManager.default.moveItem(at: file, to: backup)
            NSLog("Coffee moved unreadable settings to %@", backup.path)
            return
        }
        options = saved.options
        schedules = saved.schedules
        if let old = saved.session, let booted = saved.bootedAt, abs(booted.timeIntervalSince(bootTime())) < 60 { session = old }
    }

    func launch() {
        let center = DistributedNotificationCenter.default()
        for (name, value) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.locked = value
                    self?.updateDisplayAssertion()
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer

        if let restored = session {
            session = nil
            if isAlive(restored.reason) { try? begin(restored) }
        }
        tick()
        if session == nil, options.startOnLaunch { try? start(.indefinitely) }
    }

    // MARK: Sessions

    private func isAlive(_ reason: Reason) -> Bool {
        if let end = reason.endsAt { return end > Date() }
        if case .app(_, let pid, let startedAt) = reason { return ProcessRow(pid: pid)?.startedAt == startedAt }
        return true
    }

    private var batteryBlocked: Bool {
        guard options.batteryLimit > 0 else { return false }
        let power = readPower()
        return batteryBlocks(
            limit: options.batteryLimit, percent: power.percent, onPower: power.onPower,
            ignoreOnPower: options.ignoreBatteryLimitOnPower)
    }

    func start(_ reason: Reason) throws {
        if batteryBlocked {
            if session != nil { stopForBattery() }
            throw CoffeeError("Battery is below your \(options.batteryLimit)% limit")
        }
        try begin(Session(id: UUID(), reason: reason, startedAt: Date(), options: options))
        save()
    }

    private func begin(_ next: Session) throws {
        var types: [String] = []
        if next.options.preventSystem { types.append(kIOPMAssertPreventUserIdleSystemSleep) }
        if next.options.preventDisk { types.append("PreventDiskIdle") }
        if next.options.preventSleepOnAC { types.append(kIOPMAssertionTypePreventSystemSleep) }
        if types.isEmpty, !next.options.preventDisplay { types.append(kIOPMAssertPreventUserIdleSystemSleep) }
        var held: [IOPMAssertionID] = []
        for type in types {
            guard let id = assert(type) else {
                held.forEach { IOPMAssertionRelease($0) }
                throw CoffeeError("macOS didn't let Coffee keep your Mac awake")
            }
            held.append(id)
        }
        release()
        assertions = held
        session = next
        updateDisplayAssertion()

        if let end = next.reason.endsAt {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(wallDeadline: .now() + max(0, end.timeIntervalSinceNow), leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
            timer.resume()
            endTimer = timer
        }
        if case .app(_, let pid, _) = next.reason {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard self?.session?.id == next.id else { return }
                    self?.finish()
                }
            }
            source.resume()
            exitSource = source
        }
        onChange()
    }

    private func assert(_ type: String) -> IOPMAssertionID? {
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Coffee is keeping your Mac awake" as CFString, &id)
        return result == kIOReturnSuccess ? id : nil
    }

    private func updateDisplayAssertion() {
        let wanted = session.map { $0.options.preventDisplay && !(locked && $0.options.allowDisplaySleepWhenLocked) } ?? false
        if wanted, displayAssertion == nil {
            displayAssertion = assert(kIOPMAssertPreventUserIdleDisplaySleep)
        } else if !wanted, let id = displayAssertion {
            IOPMAssertionRelease(id)
            displayAssertion = nil
        }
    }

    private func release() {
        assertions.forEach { IOPMAssertionRelease($0) }
        assertions = []
        if let id = displayAssertion { IOPMAssertionRelease(id) }
        displayAssertion = nil
        endTimer?.cancel()
        endTimer = nil
        exitSource?.cancel()
        exitSource = nil
    }

    private func finish() {
        release()
        session = nil
        save()
        onChange()
    }

    var runningSchedule: Schedule? { schedules.first { $0.running && $0.day == dayName(of: Date()) } }

    /// Starts an open-ended session. Pauses a running schedule, which would otherwise take over again.
    func caffeinate() throws {
        try start(.indefinitely)
        setRunningSchedule(paused: true)
    }

    func decaffeinate(pausingSchedule: Bool = false) throws -> String {
        let hadSchedule = runningSchedule != nil
        if hadSchedule, !pausingSchedule, !options.decaffeinatePausesSchedules {
            throw CoffeeError("A schedule is running. Pause it in Schedule Caffeination")
        }
        let wasActive = session != nil
        setRunningSchedule(paused: true)
        finish()
        let others = externalCount
        if !wasActive { return others > 0 ? "Coffee is off, but another app keeps your Mac awake" : "Coffee is already off" }
        if others > 0 { return "Coffee is off, but another app keeps your Mac awake" }
        return hadSchedule ? "Your Mac can sleep. Today's schedule is paused" : "Your Mac can sleep"
    }

    private func setRunningSchedule(paused: Bool) {
        guard let index = schedules.firstIndex(where: { $0.running && $0.day == dayName(of: Date()) }) else { return }
        schedules[index].running = false
        schedules[index].paused = paused
        save()
        onChange()
    }

    private func stopForBattery() {
        for index in schedules.indices { schedules[index].running = false }
        finish()
    }

    // MARK: Schedules

    func setSchedules(_ added: [Schedule]) {
        for schedule in added {
            endScheduledSession(schedule.day)
            schedules.removeAll { $0.day == schedule.day }
            schedules.append(schedule)
        }
        schedules.sort { dayNames.firstIndex(of: $0.day)! < dayNames.firstIndex(of: $1.day)! }
        save()
        tick()
        onChange()
    }

    func setPaused(_ paused: Bool, day: String) throws {
        guard let index = schedules.firstIndex(where: { $0.day == day }) else { throw CoffeeError("That schedule no longer exists") }
        schedules[index].paused = paused
        schedules[index].running = false
        if paused { endScheduledSession(day) }
        save()
        tick()
        onChange()
    }

    func deleteSchedule(day: String) throws {
        guard schedules.contains(where: { $0.day == day }) else { throw CoffeeError("That schedule no longer exists") }
        schedules.removeAll { $0.day == day }
        endScheduledSession(day)
        save()
        onChange()
    }

    private func endScheduledSession(_ day: String) {
        if session?.reason.scheduledDay == day { finish() }
    }

    // MARK: Checks

    func tick() {
        let now = Date()
        if let session, !isAlive(session.reason) { finish() }
        if session != nil, batteryBlocked { stopForBattery() }

        for index in schedules.indices where !schedules[index].paused {
            let schedule = schedules[index]
            if let end = scheduleEnd(schedule, now: now) {
                guard session == nil || !schedule.running else { continue }
                let reason = Reason.schedule(day: schedule.day, from: schedule.from, to: schedule.to, endsAt: end)
                if (try? start(reason)) != nil {
                    schedules[index].running = true
                    save()
                }
            } else if schedule.running {
                schedules[index].running = false
                save()
            }
        }

        let onPower = readPower().onPower
        if onPower, !wasOnPower, options.startOnPower, session == nil { try? start(.indefinitely) }
        wasOnPower = onPower
    }

    func update(_ change: (inout Options) -> Void) {
        change(&options)
        save()
        tick()
        onChange()
    }

    var externalCount: Int { (try? readBlockers())?.filter(\.isCaffeinate).count ?? 0 }

    private func save() {
        do {
            let data = try JSONEncoder().encode(Saved(options: options, schedules: schedules, session: session, bootedAt: bootTime()))
            try data.write(to: file, options: .atomic)
        } catch {
            NSLog("Coffee couldn't save its settings: %@", error.localizedDescription)
        }
    }

    /// Ends the session for good, so the next launch starts clean.
    func quit() {
        for index in schedules.indices { schedules[index].running = false }
        finish()
    }
}

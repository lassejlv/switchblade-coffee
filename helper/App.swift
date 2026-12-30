import AppKit

@main
struct Main {
    @MainActor static let delegate = AppDelegate()

    @MainActor static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var engine: Engine!
    private var server: Server!
    private var statusItem: NSStatusItem?
    private var countdown: Timer?
    private weak var activeItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let directory = ProcessInfo.processInfo.environment["COFFEE_STATE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? URL.applicationSupportDirectory.appendingPathComponent("Switchblade Coffee")
        do {
            engine = try Engine(directory: directory)
            server = try Server(api: API(engine: engine)) { error in
                NSLog("Coffee can't listen on port %d: %@", Int(coffeePort), error.localizedDescription)
                exit(0)
            }
        } catch {
            NSLog("Coffee couldn't start: %@", error.localizedDescription)
            exit(0)
        }
        engine.onChange = { [weak self] in self?.refreshIcon() }
        engine.launch()
        refreshIcon()
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { exit(0) }
        source.resume()
        terminationSource = source
    }

    private var terminationSource: DispatchSourceSignal?

    // MARK: Menu bar

    private func refreshIcon() {
        let active = engine.session != nil
        guard engine.options.showMenuBar, active || !engine.options.hideWhenInactive else {
            if let item = statusItem { NSStatusBar.system.removeStatusItem(item) }
            statusItem = nil
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.delegate = self
            item.menu = menu
            statusItem = item
        }
        let label = active ? "Coffee, caffeinated" : "Coffee, off"
        statusItem?.button?.image = NSImage(systemSymbolName: active ? "cup.and.saucer.fill" : "cup.and.saucer", accessibilityDescription: label)
        statusItem?.button?.toolTip = engine.session.map { "Caffeinated: \(describe($0.reason, now: Date()))" } ?? "Decaffeinated"
    }

    func menuWillOpen(_ menu: NSMenu) {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refreshCountdown() } }
        RunLoop.main.add(timer, forMode: .common)
        countdown = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        countdown?.invalidate()
        countdown = nil
    }

    private func refreshCountdown() {
        guard let end = engine.session?.reason.endsAt else { return }
        activeItem?.badge = NSMenuItemBadge(string: formatDuration(Int(end.timeIntervalSinceNow.rounded(.up))))
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let reason = engine.session?.reason
        var active: NSMenuItem?

        menu.addItem(.sectionHeader(title: "Caffeinate"))
        let forever = add(menu, "Indefinitely") { $0.run { try $0.caffeinate() } }
        if reason == .indefinitely { active = forever }
        for preset in durationPresets {
            let item = add(menu, preset.label) { app in
                app.run { try $0.start(.duration(endsAt: Date().addingTimeInterval(Double(preset.seconds)), seconds: preset.seconds)) }
            }
            if case .duration(_, preset.seconds) = reason { active = item }
        }
        let until = add(menu, "Until…") { $0.chooseTime() }
        if let reason, active == nil {
            until.title = describe(reason, now: Date())
            if case .duration = reason { until.title = "Custom Duration" }
            active = until
        }
        if let active {
            active.state = .on
            (active.representedObject as? Action)?.handler = { $0.decaffeinate() }
            active.toolTip = "Click to decaffeinate"
        }
        activeItem = active
        refreshCountdown()

        menu.addItem(.separator())
        add(menu, "Decaffeinate", enabled: reason != nil) { $0.decaffeinate() }
        menu.addItem(.separator())
        menu.addItem(submenu("External Caffeination", externalMenu()))
        menu.addItem(submenu("Options for Future Sessions", optionsMenu()))
        menu.addItem(submenu("Settings", settingsMenu()))
        menu.addItem(.separator())
        add(menu, "Quit Coffee") { app in
            app.engine.quit()
            exit(0)
        }
    }

    private func externalMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let external = ((try? readBlockers()) ?? []).filter(\.isCaffeinate)
        if external.isEmpty { add(menu, "None", enabled: false) { _ in } }
        for blocker in external {
            add(menu, "Stop \(blocker.name) (\(blocker.holderPID))", enabled: blocker.stop != nil) { app in
                app.run { _ in _ = try stopBlocker(blocker) }
            }
        }
        return menu
    }

    private func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        toggle(menu, "Prevent Display Sleep", \.preventDisplay)
        toggle(menu, "Allow Display Sleep When Locked", \.allowDisplaySleepWhenLocked, enabled: engine.options.preventDisplay)
        toggle(menu, "Prevent System Sleep", \.preventSystem)
        toggle(menu, "Prevent Disk Sleep", \.preventDisk)
        toggle(menu, "Prevent System Sleep on AC Power", \.preventSleepOnAC)
        return menu
    }

    private func settingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        toggle(menu, "Start When Coffee Opens", \.startOnLaunch)
        toggle(menu, "Start When Power Is Connected", \.startOnPower)
        toggle(menu, "Decaffeinate Pauses Schedules", \.decaffeinatePausesSchedules)
        toggle(menu, "Hide Icon When Off", \.hideWhenInactive)
        menu.addItem(.separator())
        let limits = NSMenu()
        limits.autoenablesItems = false
        for limit in [0, 10, 20, 30, 40, 50] {
            let item = add(limits, limit == 0 ? "Off" : "\(limit)%") { $0.engine.update { $0.batteryLimit = limit } }
            item.state = engine.options.batteryLimit == limit ? .on : .off
        }
        limits.addItem(.separator())
        toggle(limits, "Ignore on Power Adapter", \.ignoreBatteryLimitOnPower, enabled: engine.options.batteryLimit > 0)
        menu.addItem(submenu("Battery Limit", limits))
        return menu
    }

    // MARK: Menu helpers

    final class Action {
        var handler: (AppDelegate) -> Void
        init(_ handler: @escaping (AppDelegate) -> Void) { self.handler = handler }
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, enabled: Bool = true, _ handler: @escaping (AppDelegate) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(perform(item:)), keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        item.representedObject = Action(handler)
        menu.addItem(item)
        return item
    }

    private func toggle(_ menu: NSMenu, _ title: String, _ key: WritableKeyPath<Options, Bool>, enabled: Bool = true) {
        add(menu, title, enabled: enabled) { $0.engine.update { $0[keyPath: key].toggle() } }.state =
            enabled && engine.options[keyPath: key] ? .on : .off
    }

    private func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @objc private func perform(item: NSMenuItem) { (item.representedObject as? Action)?.handler(self) }

    private func run(_ work: (Engine) throws -> Void) {
        do {
            try work(engine)
        } catch {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = (error as? CoffeeError)?.message ?? error.localizedDescription
            alert.runModal()
        }
    }

    private func decaffeinate() {
        guard let schedule = engine.runningSchedule, !engine.options.decaffeinatePausesSchedules else {
            return run { _ = try $0.decaffeinate() }
        }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Pause today's schedule?"
        alert.informativeText = "Coffee is scheduled from \(schedule.from) to \(schedule.to). It stays paused until you resume it in Schedule Caffeination."
        alert.addButton(withTitle: "Pause Schedule")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { run { _ = try $0.decaffeinate(pausingSchedule: true) } }
    }

    private func chooseTime() {
        let next = Calendar.current.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? Date()
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.minDate = Date()
        picker.dateValue = next
        picker.sizeToFit()
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Caffeinate until"
        alert.accessoryView = picker
        alert.addButton(withTitle: "Caffeinate")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = picker
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        run {
            guard picker.dateValue > Date() else { throw CoffeeError("That time has already passed") }
            try $0.start(.until(endsAt: picker.dateValue))
        }
    }
}

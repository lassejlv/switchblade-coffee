import AppKit
import Network

let coffeePort: UInt16 = 47391

/// The commands the Switchblade plugin calls. Everything stays on 127.0.0.1.
@MainActor
struct API {
    let engine: Engine

    func respond(method: String, path: String, query: [String: String]) -> (Int, [String: Any]) {
        do {
            switch (method, path) {
            case ("GET", "/status"): return (200, status())
            case ("GET", "/apps"): return (200, ["apps": apps()])
            case ("GET", "/days"): return (200, ["days": days()])
            case ("GET", "/schedules"): return (200, schedules(query["text"] ?? ""))
            case ("GET", "/blockers"): return (200, ["blockers": try blockers()])
            case ("POST", "/start"): return ok(try start(query))
            case ("POST", "/stop"): return ok(try engine.decaffeinate())
            case ("POST", "/toggle"):
                if engine.session != nil { return ok(try engine.decaffeinate()) }
                return ok(try start([:]))
            case ("POST", "/menubar"):
                engine.update { $0.showMenuBar.toggle() }
                return ok(engine.options.showMenuBar ? "Coffee is in your menu bar" : "Coffee is hidden from your menu bar")
            case ("POST", "/schedules/add"):
                let added = try parseSchedule(query["text"] ?? "")
                engine.setSchedules(added)
                return ok(added.count == 1 ? "Schedule saved" : "\(added.count) schedules saved")
            case ("POST", "/schedules/pause"):
                try engine.setPaused(true, day: query["day"] ?? "")
                return ok("Schedule paused")
            case ("POST", "/schedules/resume"):
                try engine.setPaused(false, day: query["day"] ?? "")
                return ok("Schedule resumed")
            case ("POST", "/schedules/delete"):
                try engine.deleteSchedule(day: query["day"] ?? "")
                return ok("Schedule deleted")
            case ("POST", "/blockers/stop"):
                guard let blocker = try readBlockers().first(where: { $0.id == query["id"] }) else { return ok("It has already stopped") }
                return ok(blocker.stop == .coffee ? try engine.decaffeinate() : try stopBlocker(blocker))
            default: return (404, ["ok": false, "message": "Update Coffee, then try again"])
            }
        } catch {
            return (200, ["ok": false, "message": (error as? CoffeeError)?.message ?? error.localizedDescription])
        }
    }

    private func ok(_ message: String) -> (Int, [String: Any]) { (200, ["ok": true, "message": message]) }

    private func start(_ query: [String: String]) throws -> String {
        let now = Date()
        if let pid = query["pid"] {
            guard let pid = pid_t(pid), let app = NSRunningApplication(processIdentifier: pid), let row = ProcessRow(pid: pid) else {
                throw CoffeeError("That app is no longer running")
            }
            let name = app.localizedName ?? row.name
            try engine.start(.app(name: name, pid: pid, startedAt: row.startedAt))
            return "Staying awake while \(name) is running"
        }
        if let time = query["time"] {
            var day: Date?
            if let raw = query["day"], !raw.isEmpty {
                guard let parsed = Self.dayFormatter.date(from: raw) else { throw CoffeeError("Choose a day") }
                day = parsed
            }
            let end = try parseTime(time, day: day, now: now)
            try engine.start(.until(endsAt: end))
            return "Staying awake until \(endLabel(end, now: now))"
        }
        if query["duration"] != nil || query["hours"] != nil {
            let seconds = try query["duration"].map(parseDuration) ?? parseDurationFields(
                hours: query["hours"] ?? "", minutes: query["minutes"] ?? "", seconds: query["seconds"] ?? "")
            try engine.start(.duration(endsAt: now.addingTimeInterval(Double(seconds)), seconds: seconds))
            return "Staying awake for \(formatDuration(seconds))"
        }
        try engine.caffeinate()
        return "Your Mac will stay awake"
    }

    func status() -> [String: Any] {
        let external = engine.externalCount
        let title: String, detail: String
        if let session = engine.session {
            title = "Caffeinated"
            detail = describe(session.reason, now: Date()) + (external > 0 ? " · \(external) external" : "")
        } else if external > 0 {
            title = "External caffeination"
            detail = "\(external) other \(external == 1 ? "process" : "processes")"
        } else {
            title = "Decaffeinated"
            detail = "Your Mac can sleep"
        }
        return ["active": engine.session != nil, "title": title, "detail": detail]
    }

    private func apps() -> [[String: Any]] {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }
        let named = running.map { (name: $0.localizedName ?? "PID \($0.processIdentifier)", pid: $0.processIdentifier) }
        return named
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { ["id": String($0.pid), "name": $0.name] }
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private func days() -> [[String: String]] {
        let label = DateFormatter()
        label.locale = Locale(identifier: "en_US_POSIX")
        label.dateFormat = "EEEE d MMMM"
        return (0..<14).map { offset in
            let date = Calendar.current.date(byAdding: .day, value: offset, to: Date())!
            let name = offset == 0 ? "Today" : offset == 1 ? "Tomorrow" : label.string(from: date)
            return ["id": Self.dayFormatter.string(from: date), "name": name]
        }
    }

    private func schedules(_ text: String) -> [String: Any] {
        let today = dayName(of: Date())
        var result: [String: Any] = [
            "schedules": engine.schedules.map { schedule -> [String: Any] in
                let running = schedule.running && engine.session != nil
                return [
                    "id": schedule.day, "name": schedule.day.capitalized, "times": "\(schedule.from) to \(schedule.to)",
                    "today": schedule.day == today, "paused": schedule.paused,
                    "state": schedule.paused ? "Paused" : running ? "Running" : "Scheduled",
                ]
            }
        ]
        if !text.trimmingCharacters(in: .whitespaces).isEmpty {
            do {
                let parsed = try parseSchedule(text)
                result["preview"] = "\(daysLabel(parsed)), \(parsed[0].from) to \(parsed[0].to)"
            } catch {
                result["hint"] = (error as? CoffeeError)?.message ?? ""
            }
        }
        return result
    }

    private func blockers() throws -> [[String: Any]] {
        try readBlockers().map { blocker in
            let stop: (title: String, confirm: String)
            switch blocker.stop {
            case .coffee: stop = ("Decaffeinate", "")
            case .caffeinate: stop = ("Stop Caffeinate Process", "Stop caffeinate (\(blocker.holderPID))? Whatever started it keeps running.")
            case .app: stop = ("Quit \(blocker.target!.name)", "Quit \(blocker.target!.name)? It may ask you to save changes first.")
            case .process: stop = ("Stop \(blocker.name)", "Stop \(blocker.name)? Whatever it's doing will be interrupted.")
            case nil: stop = ("", "")
            }
            return [
                "id": blocker.id, "name": blocker.name, "via": blocker.name == blocker.holder || blocker.stop == .coffee ? "" : "via \(blocker.holder)",
                "summary": blocker.summary, "detail": blocker.detail, "system": blocker.isSystem, "pid": String(blocker.holderPID),
                "caffeinate": blocker.isCaffeinate || blocker.stop == .coffee, "stop": stop.title, "confirm": stop.confirm,
            ]
        }
    }
}

/// A one-request-per-connection HTTP server on the loopback interface.
@MainActor
final class Server {
    private let listener: NWListener
    private let api: API

    init(api: API, onFailure: @escaping @MainActor (NWError) -> Void) throws {
        self.api = api
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: coffeePort)!)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { MainActor.assumeIsolated { onFailure(error) } }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                connection.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { connection.cancel() }
                self?.receive(connection, Data())
            }
        }
        listener.start(queue: .main)
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, error == nil else { return connection.cancel() }
                let received = buffer + (data ?? Data())
                if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                    self.reply(connection, String(decoding: received[..<end.lowerBound], as: UTF8.self))
                } else if done || received.count > 16384 {
                    connection.cancel()
                } else {
                    self.receive(connection, received)
                }
            }
        }
    }

    private func reply(_ connection: NWConnection, _ head: String) {
        let (code, body) = handle(head)
        let json = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + json, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func handle(_ head: String) -> (Int, [String: Any]) {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        // Web pages can reach this port too. They can't send this header without permission, which is never
        // given, and the Host check stops a site that points its own name at 127.0.0.1.
        guard headers["host"] == "127.0.0.1:\(coffeePort)", headers["x-coffee"] == "1", headers["origin"] == nil else {
            return (403, ["ok": false, "message": "Not allowed"])
        }
        guard request.count == 3, let url = URLComponents(string: String(request[1])) else {
            return (400, ["ok": false, "message": "Bad request"])
        }
        let query = Dictionary((url.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        return api.respond(method: String(request[0]), path: url.path, query: query)
    }
}

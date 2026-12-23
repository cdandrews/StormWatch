import SwiftUI
import AppKit
import ServiceManagement

@MainActor
final class Monitor: ObservableObject {
    private let defaults = UserDefaults.standard
    @Published var host: String = UserDefaults.standard.string(forKey: "host") ?? "" { didSet { defaults.set(host, forKey: "host"); if oldValue != host { selected = []; targets = []; bridgeOK = false; bridge = "Not checked" } } }
    @Published var zone: String = UserDefaults.standard.string(forKey: "zone") ?? "NCC081" { didSet { defaults.set(zone, forKey: "zone"); if oldValue != zone { active = []; weatherOK = false; weather = "Waiting for check" } } }
    @Published var contact: String = UserDefaults.standard.string(forKey: "contact") ?? "" { didSet { defaults.set(contact, forKey: "contact") } }
    @Published var wake: Bool = UserDefaults.standard.object(forKey: "wake") as? Bool ?? true { didSet { defaults.set(wake, forKey: "wake") } }
    @Published var selected: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "selected") ?? []) { didSet { defaults.set(Array(selected), forKey: "selected") } }
    @Published var targets: [HueTarget] = []
    @Published var discoveries: [String] = []
    @Published var weather = "Waiting for first check"
    @Published var bridge = "Not checked"
    @Published var active: [WeatherAlert] = []
    @Published var lastCheck: Date?
    @Published var nextCheck: Date?
    @Published var log: [String] = []
    @Published var busy = false
    @Published var loginEnabled = SMAppService.mainApp.status == .enabled
    @Published var issue: String?
    @Published var weatherOK = false
    @Published var bridgeOK = false
    @Published var checking = false
    @Published var hueChecking = false
    @Published var tab = "Status"
    @Published var testConfirm = false
    @Published var pairConfirm = false
    private var delivered = UserDefaults.standard.dictionary(forKey: "delivered") as? [String: Double] ?? [:]
    private var worker: Task<Void, Never>?
    var logURL: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("StormWatch/activity.log") }
    var configured: Bool { !selected.isEmpty && paired }
    var paired: Bool { pin != nil && Vault.read(host: host) != nil }
    var pin: String? { defaults.string(forKey: "pin:" + host) }
    var warning: Bool { active.contains { $0.properties.event == "Tornado Warning" } }
    var watch: Bool { active.contains { $0.properties.event == "Tornado Watch" } }
    var statusColor: Color { warning ? .red : (!weatherOK || !bridgeOK || !configured ? .orange : watch ? .yellow : .green) }
    var statusTitle: String { warning ? "TORNADO WARNING" : !weatherOK ? "Weather feed not verified" : !configured ? "Setup required" : !bridgeOK ? "Hue connection issue" : watch ? "Tornado watch" : "Monitoring" }
    init() {
        if let content = try? String(contentsOf: logURL, encoding: .utf8) { log = Array(content.split(separator: "\n").suffix(30).map(String.init).reversed()) }
        record("StormWatch started")
        worker = Task { [weak self] in
            while !Task.isCancelled {
                let began = Date()
                await self?.poll()
                let delay = max(1, Weather.interval - Date().timeIntervalSince(began))
                self?.nextCheck = Date().addingTimeInterval(delay)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }
    func record(_ message: String) {
        let line = ISO8601DateFormatter().string(from: Date()) + "  " + message
        log.insert(line, at: 0)
        if log.count > 50 { log.removeLast(log.count - 50) }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let attrs = try? fm.attributesOfItem(atPath: logURL.path), (attrs[.size] as? NSNumber)?.intValue ?? 0 > 1_000_000 {
                let old = logURL.appendingPathExtension("previous")
                if fm.fileExists(atPath: old.path) { try? fm.removeItem(at: old) }
                try fm.moveItem(at: logURL, to: old)
            }
            let bytes = Data((line + "\n").utf8)
            if fm.fileExists(atPath: logURL.path) {
                let file = try FileHandle(forWritingTo: logURL)
                try file.seekToEnd(); try file.write(contentsOf: bytes); try file.close()
            } else { try bytes.write(to: logURL, options: .atomic) }
        } catch { issue = "Activity log unavailable." }
    }
    func safe(_ error: Error, fallback: String) -> String { (error as? AppError)?.errorDescription ?? fallback }
    func discover() async {
        guard !busy else { return }; busy = true; defer { busy = false }
        do {
            discoveries = try await Hue.discover()
            if discoveries.count == 1 { host = discoveries[0] }
            issue = discoveries.isEmpty ? "No bridge found. Enter its IP address from the Hue app or router." : nil
        } catch { issue = "Discovery failed. Enter the bridge IP manually." }
    }
    func pair() async {
        guard !busy, !hueChecking else { return }; busy = true; defer { busy = false }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard Hue.isPrivateIP(address) else { throw AppError.message("Enter a private IPv4 address.") }
            let fingerprint = try await Hue.pair(host: address)
            if address != host || pin != fingerprint { selected = []; delivered = [:]; defaults.set(delivered, forKey: "delivered") }
            host = address
            defaults.set(fingerprint, forKey: "pin:" + address)
            record("Hue Bridge paired")
            await refresh()
            issue = nil
        } catch { issue = safe(error, fallback: "Pairing failed. Check the bridge IP, network, and physical link button.") }
    }
    func refresh() async {
        guard let pin, let key = Vault.read(host: host) else {
            bridgeOK = false; bridge = "Not paired"; targets = []; return
        }
        do {
            targets = try await Hue.targets(host: host, pin: pin, key: key)
            let missing = selected.subtracting(Set(targets.map(\.id)))
            let unreachable = targets.filter { selected.contains($0.id) && !$0.reachable }
            bridgeOK = missing.isEmpty && unreachable.isEmpty
            bridge = !missing.isEmpty ? "Selected targets missing" : !unreachable.isEmpty ? "\(unreachable.count) target(s) unreachable" : "Connected"
        } catch {
            bridgeOK = false; bridge = safe(error, fallback: "Bridge unreachable or certificate changed")
            record("Hue check failed: " + bridge)
        }
    }
    func poll() async {
        guard !checking else { return }
        checking = true; defer { checking = false }
        let checkZone = zone
        do {
            let data = try await Weather.fetch(zone: checkZone, contact: contact)
            let alerts = try Weather.alerts(data: data, includeWatch: true)
            guard checkZone == zone else { return }
            let prior = Set(active.map(\.id))
            active = alerts
            for alert in active where !prior.contains(alert.id) { record(alert.properties.event + ": " + (alert.properties.headline ?? "NWS alert")) }
            weather = "Connected"
            weatherOK = true; lastCheck = Date()
        } catch {
            if weatherOK || weather != "Check failed" { record("NWS check failed; alert state is stale") }
            weather = "Check failed"; weatherOK = false
            // Preserve last known warnings on feed failure; do not imply all-clear.
        }
        if !busy && !hueChecking {
            hueChecking = true
            Task { await self.deliverWarnings(); self.hueChecking = false }
        }
    }
    func deliverWarnings() async {
        await refresh()
        // Retry undelivered warning/target combinations every poll. Never flash on a Watch.
        let valid = active.filter { $0.properties.event == "Tornado Warning" && (Weather.date($0.properties.expires).map { $0 > Date() } ?? false) }
        let now = Date().timeIntervalSince1970
        delivered = delivered.filter { $0.value > now - 604800 }
        guard let pin, let key = Vault.read(host: host), !selected.isEmpty else { return }
        let address = host
        for alert in valid {
            for target in targets where selected.contains(target.id) {
                guard (Weather.date(alert.properties.expires).map { $0 > Date() } ?? false), active.contains(where: { $0.id == alert.id }) else { break }
                let marker = address + "|" + alert.id + "|" + target.id
                if delivered[marker] != nil { continue }
                do {
                    try await Hue.flash(host: address, pin: pin, key: key, target: target, wake: wake)
                    if target.reachable { delivered[marker] = now; defaults.set(delivered, forKey: "delivered"); record("Warning flash accepted: " + target.name) }
                    else { bridgeOK = false; bridge = "Some selected lights unreachable; retrying"; record("Flash accepted but target reported unreachable: " + target.name) }
                } catch { bridgeOK = false; bridge = "Alert delivery failed; retrying"; record("Warning flash failed: " + target.name) }
            }
        }
    }
    func test() async {
        guard !busy, !hueChecking, let pin, let key = Vault.read(host: host), !selected.isEmpty else { return }
        busy = true; defer { busy = false }
        await refresh()
        let chosen = targets.filter { selected.contains($0.id) }
        var count = 0
        for target in chosen {
            do { try await Hue.flash(host: host, pin: pin, key: key, target: target, wake: wake); count += 1; record("TEST accepted: " + target.name) }
            catch { record("TEST failed: " + target.name) }
        }
        issue = "TEST: \(count) of \(selected.count) target commands accepted. Confirm the lights actually flashed."
    }
    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            if enabled && !loginEnabled { issue = "Enable StormWatch in System Settings → General → Login Items." }
        } catch { loginEnabled = SMAppService.mainApp.status == .enabled; issue = "Login item registration failed. Move StormWatch.app to Applications and try again." }
    }
}

struct Panel: View {
    @ObservedObject var model: Monitor
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "cloud.bolt.rain.fill").font(.system(size: 27)).foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("StormWatch").font(.title2.bold())
                    Text("NWS · Hue emergency alert").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { NSApplication.shared.terminate(nil) } label: { Image(systemName: "power") }.buttonStyle(.borderless).help("Quit StormWatch (monitoring stops)")
            }
            Picker("", selection: $model.tab) { ForEach(["Status", "Setup", "Activity"], id: \.self) { Text($0) } }.pickerStyle(.segmented)
            if model.tab == "Status" { status }
            if model.tab == "Setup" { setup.disabled(model.busy || model.hueChecking) }
            if model.tab == "Activity" { activity }
            if let issue = model.issue {
                HStack(alignment: .top) { Image(systemName: "info.circle"); Text(issue).font(.caption); Spacer(); Button { model.issue = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless) }
                    .padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            Text("Supplemental alert only. Keep phone emergency alerts and NOAA Weather Radio enabled.").font(.caption2).foregroundStyle(.secondary)
        }.padding(18).frame(width: 400)
          .confirmationDialog("Flash the selected lights now?", isPresented: $model.testConfirm) {
              Button("Run test") { Task { await model.test() } }
          } message: { Text("This is a test, not a weather alert. Let others in the house know first.") }
          .confirmationDialog("Pair with your Hue Bridge?", isPresented: $model.pairConfirm) {
              Button("Pair now") { Task { await model.pair() } }
          } message: { Text("Confirm the private IP is your bridge, press its physical link button, then select Pair now. StormWatch will trust this bridge certificate on first pairing.") }
    }
    var status: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle().fill(model.statusColor).frame(width: 12, height: 12)
                Text(model.statusTitle).font(.headline)
                Spacer()
                if model.checking { ProgressView().controlSize(.small) }
            }.padding(12).background(model.statusColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
            if !model.weatherOK { Text("No fresh weather data. Do not interpret this as an all-clear.").foregroundStyle(.orange).font(.caption) }
            ForEach(model.active) { alert in
                VStack(alignment: .leading, spacing: 4) {
                    Text(alert.properties.event).bold().foregroundStyle(alert.properties.event == "Tornado Warning" ? .red : .orange)
                    Text(alert.properties.headline ?? alert.properties.areaDesc ?? "Weather alert").font(.caption)
                    if let instruction = alert.properties.instruction { Text(instruction).font(.caption).lineLimit(4) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            metric("NWS feed", model.weather)
            metric("Hue Bridge", model.bridge)
            metric("County / zone", model.zone)
            metric("Selected targets", String(model.selected.count))
            metric("Last successful check", model.lastCheck?.formatted(date: .omitted, time: .standard) ?? "Never")
            metric("Polling", "Every 60 seconds")
            Divider()
            HStack {
                Button("Test lights") { model.testConfirm = true }.buttonStyle(.borderedProminent).disabled(!model.configured || model.busy || model.hueChecking)
                Spacer()
                Button("Configure") { model.tab = "Setup" }
            }
        }
    }
    func metric(_ name: String, _ value: String) -> some View {
        HStack { Text(name).foregroundStyle(.secondary); Spacer(); Text(value).fontWeight(.medium).multilineTextAlignment(.trailing) }.font(.subheadline)
    }
    var setup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Weather feed").font(.headline)
            TextField("County / zone code", text: $model.zone).textFieldStyle(.roundedBorder)
            Text("NCC081 = Guilford County, NC. Tornado warnings flash lights; watches are shown but do not flash.").font(.caption).foregroundStyle(.secondary)
            TextField("Optional NWS contact email", text: $model.contact).textFieldStyle(.roundedBorder)
            Divider()
            Text("Hue Bridge").font(.headline)
            HStack {
                TextField("Bridge private IP address", text: $model.host).textFieldStyle(.roundedBorder)
                Button("Find") { Task { await model.discover() } }.disabled(model.busy)
            }
            ForEach(model.discoveries, id: \.self) { address in Button(address) { model.host = address }.buttonStyle(.plain).foregroundStyle(.cyan) }
            HStack {
                Button(model.paired ? "Re-pair" : "Pair bridge") { model.pairConfirm = true }.disabled(model.busy || model.hueChecking)
                Button("Refresh lights") { Task { await model.refresh() } }.disabled(!model.paired || model.busy || model.hueChecking)
                Spacer()
                Text(model.paired ? "Paired" : "Not paired").font(.caption).foregroundStyle(model.paired ? .green : .secondary)
            }
            Text("Select rooms or individual lights").font(.subheadline.bold())
            if model.targets.isEmpty { Text(model.paired ? "No lights loaded. Refresh lights and check bridge status." : "Pair your bridge to load available lights and rooms.").font(.caption).foregroundStyle(.secondary) }
            else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(model.targets) { t in
                            Toggle(isOn: Binding(get: { model.selected.contains(t.id) }, set: { value in if value { model.selected.insert(t.id) } else { model.selected.remove(t.id) } })) {
                                HStack { Text(t.name); Spacer(); Text(t.kind).font(.caption).foregroundStyle(.secondary); if !t.reachable { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) } }
                            }.toggleStyle(.checkbox)
                        }
                    }.padding(6)
                }.frame(height: 150)
                Text("Avoid selecting both a room and its individual lights.").font(.caption2).foregroundStyle(.secondary)
            }
            Toggle("Turn on lights before blinking", isOn: $model.wake)
            Toggle("Open at login", isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
        }
    }
    var activity: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text("Recent activity").font(.headline); Spacer(); Button("Open log") { NSWorkspace.shared.open(model.logURL) } }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 260)
        }
    }
}

@main
struct StormWatchApp: App {
    @StateObject private var model = Monitor()
    var body: some Scene {
        MenuBarExtra {
            Panel(model: model)
        } label: {
            Image(systemName: model.warning ? "exclamationmark.triangle.fill" : model.weatherOK && model.bridgeOK && model.configured ? "cloud.bolt" : "cloud.bolt.rain")
            if model.warning { Text("TORNADO") }
        }.menuBarExtraStyle(.window)
    }
}

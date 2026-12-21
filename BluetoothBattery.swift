import Cocoa
import CoreBluetooth
import IOBluetooth
import IOKit.ps
import ServiceManagement
import SwiftUI

// MARK: - Devices

/// What kind of accessory it is, for its symbol.
enum Kind: String {
    case keyboard, mouse, magicMouse, trackpad, airpods, airpodsPro, airpodsMax, airpodsCase
    case headphones, gameController, pencil, speaker, other

    /// SF Symbols to try in order: newer names first, so older macOS falls back to something sensible.
    var symbols: [String] {
        switch self {
        case .keyboard: return ["keyboard"]
        case .mouse: return ["computermouse"]
        case .magicMouse: return ["magicmouse", "computermouse"]
        case .trackpad: return ["rectangle.and.hand.point.up.left", "hand.point.up.left"]
        case .airpods: return ["airpods.gen3", "airpods"]
        case .airpodsPro: return ["airpodspro"]
        case .airpodsMax: return ["airpodsmax", "headphones"]
        case .airpodsCase: return ["airpods.chargingcase.wireless", "airpodspro.chargingcase.wireless", "battery.100percent"]
        case .headphones: return ["headphones"]
        case .gameController: return ["gamecontroller"]
        case .pencil: return ["applepencil", "pencil"]
        case .speaker: return ["hifispeaker"]
        case .other: return ["dot.radiowaves.left.and.right"]
        }
    }

    var symbol: String {
        symbols.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? "battery.100percent"
    }

    /// The name and the category macOS reports. The name goes first: some keyboards report
    /// themselves as a mouse (Logitech's MX Keys does).
    static func detect(name: String, category: String?, vendor: Int?, product: Int?) -> Kind {
        let n = name.lowercased()
        let apple = vendor == 76
        if n.contains("airpods max") || (apple && [0x200A, 0x201F].contains(product ?? 0)) { return .airpodsMax }
        if n.contains("airpods pro") || (apple && [0x200E, 0x2014, 0x2024, 0x2027].contains(product ?? 0)) { return .airpodsPro }
        if n.contains("airpods") { return .airpods }
        if n.contains("trackpad") { return .trackpad }
        if n.contains("magic mouse") { return .magicMouse }
        if n.contains("keyboard") || n.contains("keys") { return .keyboard }
        if n.contains("mouse") || n.contains("mx master") || n.contains("mx anywhere") || n.contains("mx ergo") { return .mouse }
        if n.contains("pencil") { return .pencil }
        if ["controller", "dualsense", "dualshock", "xbox", "joy-con"].contains(where: n.contains) { return .gameController }
        if n.contains("beats") || n.contains("headphone") || n.contains("buds") { return .headphones }
        switch category?.lowercased() ?? "" {
        case "keyboard": return .keyboard
        case "mouse": return apple ? .magicMouse : .mouse
        case "trackpad": return .trackpad
        case "audio battery case": return .airpodsCase
        case "headset", "headphones", "audio": return apple ? .airpods : .headphones
        case "game controller", "gamepad": return .gameController
        case "speaker": return .speaker
        default: return .other
        }
    }
}

struct Part {
    let label: String   // "L", "R", "Case"
    let percent: Int
    let charging: Bool
}

struct Device {
    let id: String          // name + product, stable across reconnects and relaunches
    let name: String
    var kind: Kind
    let percent: Int
    let charging: Bool      // charging, or held full on power
    let charged: Bool
    let lowLevel: Int
    let minutesToFull: Int?
    var parts: [Part] = []  // AirPods: left and right
    var batteryCase: Part?  // AirPods: the case

    var isLow: Bool { !charging && percent <= lowLevel }
    /// A charging case is a part of AirPods, not a device you'd reach for, so it never takes the menu bar.
    var countsForMenuBar: Bool { kind != .airpodsCase }
}

/// macOS keeps every Bluetooth accessory that reports a battery (AirPods, Magic and Logitech
/// keyboards and mice, game controllers…) as a power source, the same list `pmset -g accps` prints.
/// The public IOPSCopyPowerSourcesInfo only returns the Mac's own battery, so this uses
/// IOPSCopyPowerSourcesByType, loaded at runtime: if a future macOS drops it, the list is just empty.
enum PowerSources {
    private typealias ByType = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
    private static let byType: ByType? = {
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let sym = dlsym(h, "IOPSCopyPowerSourcesByType") else { return nil }
        return unsafeBitCast(sym, to: ByType.self)
    }()

    static func accessories() -> [Device] {
        // type 0 = every power source; keep the accessories
        guard let blob = byType?(0)?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return [] }
        let raw = list.compactMap { IOPSGetPowerSourceDescription(blob, $0)?.takeUnretainedValue() as? [String: Any] }
            .filter { ($0["Type"] as? String) == "Accessory Source" && ($0["Is Present"] as? Bool ?? true) }

        var devices: [Device] = []
        var cases: [String: Part] = [:]   // group id -> case, attached to its AirPods below
        var looseCases: [[String: Any]] = []
        for d in raw {
            if (d["Part Identifier"] as? String) == "Case" {
                if let group = d["Group Identifier"] as? String { cases[group] = part(d, label: "Case") }
                looseCases.append(d)
                continue
            }
            var dev = device(d)
            dev.parts = (d["Combined Parts"] as? [[String: Any]] ?? []).compactMap { p in
                guard let id = p["Part Identifier"] as? String else { return nil }
                return part(p, label: id == "Left" ? "L" : id == "Right" ? "R" : id)
            }.sorted { $0.label < $1.label }
            devices.append(dev)
        }
        // attach cases to their AirPods; a case whose AirPods aren't around is listed on its own
        let groups = Dictionary(raw.compactMap { d -> (String, String)? in
            guard (d["Part Identifier"] as? String) != "Case", let g = d["Group Identifier"] as? String,
                  let n = d["Name"] as? String else { return nil }
            return (g, n)
        }, uniquingKeysWith: { a, _ in a })
        for (i, dev) in devices.enumerated() {
            if let g = groups.first(where: { $0.value == dev.name })?.key { devices[i].batteryCase = cases[g] }
        }
        for c in looseCases where groups[c["Group Identifier"] as? String ?? ""] == nil {
            var dev = device(c)
            dev.kind = .airpodsCase
            devices.append(dev)
        }
        return devices
    }

    private static func percent(_ d: [String: Any]) -> Int {
        let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0
        let max = d[kIOPSMaxCapacityKey] as? Int ?? 100
        return max > 0 && max != 100 ? Int((Double(cur) / Double(max) * 100).rounded()) : cur
    }

    private static func onPower(_ d: [String: Any]) -> Bool {
        (d[kIOPSIsChargingKey] as? Bool ?? false) || (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
    }

    private static func part(_ d: [String: Any], label: String) -> Part {
        Part(label: label, percent: percent(d), charging: onPower(d))
    }

    private static func device(_ d: [String: Any]) -> Device {
        let name = d[kIOPSNameKey] as? String ?? "Accessory"
        let vendor = d["Vendor ID"] as? Int, product = d["Product ID"] as? Int
        let toFull = d[kIOPSTimeToFullChargeKey] as? Int
        return Device(id: "\(name)#\(product ?? 0)", name: name,
                      kind: Kind.detect(name: name, category: d["Accessory Category"] as? String, vendor: vendor, product: product),
                      percent: percent(d), charging: onPower(d), charged: d[kIOPSIsChargedKey] as? Bool ?? false,
                      lowLevel: d["Low Warn Level"] as? Int ?? 20,
                      minutesToFull: toFull.flatMap { $0 > 0 ? $0 : nil })
    }
}

/// Headsets that macOS doesn't report a battery for, read over Bluetooth LE instead.
///
/// Some headsets (Yealink's BH76, for one) are connected as classic Bluetooth audio but never send
/// their level over it. They do advertise the standard Battery service over Bluetooth LE alongside.
/// This connects only to an LE advertiser that belongs to one of your own connected devices: same
/// name, or the end of that device's Bluetooth address in its advertisement. Their LE identity
/// changes now and then, so they are matched afresh each time.
final class LEBatteries: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = LEBatteries()
    var onChange: (() -> Void)?

    private struct Wanted { let name: String; let addressTail: [UInt8]; let kind: Kind }
    private let batteryService = CBUUID(string: "180F"), batteryLevel = CBUUID(string: "2A19")
    private var central: CBCentralManager?
    private var wanted: [String: Wanted] = [:]                     // by name
    private var levels: [String: Int] = [:]                        // by name
    private var links: [UUID: (peripheral: CBPeripheral, name: String)] = [:]
    private var lastTry: [String: Date] = [:]

    /// Classic devices that are connected but missing from macOS's own list (`known`).
    func update(known: Set<String>) {
        // The first call asks for Bluetooth access once; if it was turned down, stay out of the way.
        guard CBManager.authorization != .denied, CBManager.authorization != .restricted else { return }
        let connected = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [])
            .filter { $0.isConnected() && !known.contains($0.name ?? "") }
        var next: [String: Wanted] = [:]
        for d in connected {
            guard let name = d.name, let address = d.addressString else { continue }
            let bytes = address.split(whereSeparator: { $0 == "-" || $0 == ":" }).compactMap { UInt8($0, radix: 16) }
            let audio = d.deviceClassMajor == kBluetoothDeviceClassMajorAudio
            next[name] = Wanted(name: name, addressTail: Array(bytes.suffix(3)),
                                kind: Kind.detect(name: name, category: audio ? "headphones" : nil, vendor: nil, product: nil))
        }
        wanted = next
        levels = levels.filter { next[$0.key] != nil }
        for (id, link) in links where next[link.name] == nil {
            central?.cancelPeripheralConnection(link.peripheral)
            links[id] = nil
        }
        if wanted.isEmpty { central?.stopScan(); return }
        if central == nil { central = CBCentralManager(delegate: self, queue: nil) } else { scanIfNeeded() }
    }

    func devices() -> [Device] {
        levels.compactMap { name, percent in
            guard let w = wanted[name] else { return nil }
            return Device(id: "\(name)#le", name: name, kind: w.kind, percent: percent,
                          charging: false, charged: false, lowLevel: 20, minutesToFull: nil)
        }
    }

    private func scanIfNeeded() {
        guard let central, central.state == .poweredOn else { return }
        let linked = Set(links.values.map(\.name))
        if wanted.keys.allSatisfy(linked.contains) { central.stopScan() }
        else if !central.isScanning { central.scanForPeripherals(withServices: [batteryService]) }
    }

    /// Whether `bytes` holds `part` somewhere (the maker data after its 2-byte company ID).
    private func contains(_ bytes: ArraySlice<UInt8>, _ part: [UInt8]) -> Bool {
        guard part.count == 3, bytes.count >= 3 else { return false }
        let b = Array(bytes)
        return (0...(b.count - 3)).contains { Array(b[$0..<$0 + 3]) == part }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) { scanIfNeeded() }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData ad: [String: Any], rssi: NSNumber) {
        guard links[p.identifier] == nil else { return }
        let advName = p.name ?? ad[CBAdvertisementDataLocalNameKey] as? String
        let maker = [UInt8](ad[CBAdvertisementDataManufacturerDataKey] as? Data ?? Data())
        let linked = Set(links.values.map(\.name))
        guard let match = wanted.values.first(where: { w in
            !linked.contains(w.name) && (advName == w.name || contains(maker.dropFirst(2), w.addressTail))
        }) else { return }
        // a device that keeps hanging up gets a minute's rest between tries
        if let t = lastTry[match.name], Date().timeIntervalSince(t) < 60 { return }
        lastTry[match.name] = Date()
        links[p.identifier] = (p, match.name)
        p.delegate = self
        central.connect(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        p.discoverServices([batteryService])
        scanIfNeeded()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        links[p.identifier] = nil
        scanIfNeeded()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        links[p.identifier] = nil   // the last level stays until the headset itself goes away
        scanIfNeeded()
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] where s.uuid == batteryService { p.discoverCharacteristics([batteryLevel], for: s) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for c in s.characteristics ?? [] where c.uuid == batteryLevel {
            p.readValue(for: c)
            if c.properties.contains(.notify) { p.setNotifyValue(true, for: c) }   // live updates while connected
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == batteryLevel, let v = c.value?.first, v <= 100, let name = links[p.identifier]?.name else { return }
        if levels[name] != Int(v) {
            levels[name] = Int(v)
            onChange?()
        }
    }
}

/// The device the menu bar shows: the one you pinned, else the lowest one that isn't charging,
/// else (everything is charging) the lowest of all.
func menuBarDevice(_ devices: [Device], pinned: String?) -> Device? {
    if let pinned, let d = devices.first(where: { $0.id == pinned }) { return d }
    let pool = devices.contains(where: \.countsForMenuBar) ? devices.filter(\.countsForMenuBar) : devices
    let lowest: (Device, Device) -> Bool = { ($0.percent, $0.name) < ($1.percent, $1.name) }
    return pool.filter { !$0.charging }.min(by: lowest) ?? pool.min(by: lowest)
}

// MARK: - Time left

/// Learns how fast each device drains (or charges) from the moments its level changes.
///
/// Draining is measured in "use time": only time while the Mac is awake and the device is
/// connected counts, so a night asleep or a week in a drawer doesn't make a mouse look like it
/// lasts forever. To turn that into days, it also learns what share of the day you use it.
final class LevelTracker {
    struct Point: Codable { var use: Double; var date: Date; var percent: Int }
    struct Track: Codable {
        var use: Double = 0            // seconds of use counted so far
        var lastSeen: Date?
        var charging = false
        var points: [Point] = []       // level changes since the last switch between charging and draining
    }

    static let shared = LevelTracker()
    private var tracks: [String: Track] = [:]
    private let key = "levelTracks"
    private let maxGap: TimeInterval = 5 * 60   // longer between looks = the Mac slept or the device was away

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode([String: Track].self, from: data) {
            // forget devices not seen for a month
            tracks = saved.filter { Date().timeIntervalSince($0.value.lastSeen ?? .distantPast) < 30 * 86400 }
        }
    }

    /// The Mac is going to sleep or just woke: the gap must not count as use.
    func pause() { for k in tracks.keys { tracks[k]?.lastSeen = nil } }

    func record(_ devices: [Device], now: Date = Date()) {
        for d in devices {
            var t = tracks[d.id] ?? Track()
            if let last = t.lastSeen, now.timeIntervalSince(last) < maxGap { t.use += now.timeIntervalSince(last) }
            t.lastSeen = now
            let point = Point(use: t.use, date: now, percent: d.percent)
            if t.charging != d.charging || t.points.isEmpty {
                t.charging = d.charging
                t.points = [point]
            } else if let last = t.points.last, last.percent != d.percent {
                // a level going the wrong way (charged over a cable we can't see, or a reading glitch): start over
                let wrongWay = d.charging ? d.percent < last.percent : d.percent > last.percent
                if wrongWay { t.points = [point] } else { t.points.append(point) }
                if t.points.count > 60 { t.points.removeFirst(t.points.count - 60) }
            }
            tracks[d.id] = t
        }
        if let data = try? JSONEncoder().encode(tracks) { UserDefaults.standard.set(data, forKey: key) }
    }

    enum Estimate {
        case useLeft(TimeInterval)       // hours of use
        case daysLeft(Double)            // calendar days at your usual use
        case toFull(TimeInterval)
        case learning
    }

    func estimate(_ d: Device, now: Date = Date()) -> Estimate? {
        if d.charging {
            if d.charged || d.percent >= 100 { return nil }
            if let m = d.minutesToFull { return .toFull(TimeInterval(m * 60)) }
            // charging happens while the Mac sleeps too, so this one uses the clock
            guard let t = tracks[d.id], let first = t.points.first, let last = t.points.last,
                  last.percent - first.percent >= 2 else { return .learning }
            let rate = Double(last.percent - first.percent) / last.date.timeIntervalSince(first.date)
            let left = Double(100 - d.percent) / rate - now.timeIntervalSince(last.date)
            return .toFull(max(left, 60))
        }
        guard let t = tracks[d.id], let first = t.points.first, let last = t.points.last else { return .learning }
        let dropped = first.percent - last.percent
        let span = last.use - first.use
        // a couple of steps and some real use before guessing: levels come in whole percents (or 5s, 10s)
        guard dropped >= 2, span >= 30 * 60 else { return .learning }
        // per-percent pace so far, slowed down if it's been longer than that since the last drop
        let rate = min(Double(dropped) / span, Double(dropped) / (t.use - first.use))
        let sinceDrop = t.use - last.use
        let useLeft = max(Double(d.percent) / rate - sinceDrop, Double(d.percent) / rate * 0.5)
        if useLeft < 12 * 3600 { return .useLeft(useLeft) }
        // share of the calendar the device has been in use, to turn use time into days
        let share = min(1, max(0.02, (t.use - first.use) / now.timeIntervalSince(first.date)))
        return .daysLeft(useLeft / share / 86400)
    }
}

func duration(_ s: TimeInterval) -> String {
    let m = Int((s / 60).rounded())
    if m < 60 { return "\(max(m, 1)) min" }
    let h = m / 60, r = m % 60
    // an estimate this rough doesn't need minutes past a few hours
    if h >= 4 || r == 0 { return "\(r >= 30 && h < 4 ? h + 1 : h) h" }
    return "\(h) h \(r) min"
}

/// The line under a device's name: what it's doing and, when we can tell, how long it has left.
func statusLine(_ d: Device) -> String {
    let est = LevelTracker.shared.estimate(d)
    if d.charging {
        if d.charged || d.percent >= 100 { return "Charged" }
        if case .toFull(let s)? = est { return "Charging · full in about \(duration(s))" }
        return "Charging"
    }
    switch est {
    case .useLeft(let s)?: return "About \(duration(s)) of use left"
    case .daysLeft(let days)?:
        if days < 1.5 { return "About \(duration(days * 86400)) left" }
        return "About \(Int(days.rounded())) days left"
    default: return d.isLow ? "Low battery" : "Estimating time left…"
    }
}

// MARK: - Menu rows

/// "40 %" or "40%", as the Mac's region writes it
func pct(_ p: Int) -> String { (Double(p) / 100).formatted(.percent) }

/// A battery like the macOS one: red when low, green while charging.
struct BatteryGlyph: View {
    let percent: Int
    let charging: Bool
    let low: Bool

    var body: some View {
        HStack(spacing: 1) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3.5).strokeBorder(Color.primary.opacity(0.4), lineWidth: 1)
                RoundedRectangle(cornerRadius: 2)
                    .fill(charging ? Color.green : low ? Color.red : Color.primary)
                    .frame(width: max(2, 19 * CGFloat(min(100, max(0, percent))) / 100))
                    .padding(2)
            }
            .frame(width: 25, height: 12)
            RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.4)).frame(width: 1.5, height: 4)
        }
        .overlay(alignment: .center) {
            if charging {
                Image(systemName: "bolt.fill").font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.35), radius: 0.5).offset(x: -1)
            }
        }
        .accessibilityHidden(true)
    }
}

struct DeviceRow: View {
    let device: Device
    let status: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: device.kind.symbol)
                .font(.system(size: 14))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(0.09)))
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                if !device.parts.isEmpty || device.batteryCase != nil {
                    Text(partsLine).font(.system(size: 11).monospacedDigit()).lineLimit(1).foregroundStyle(.secondary)
                }
                Text(status).font(.system(size: 11)).lineLimit(1).foregroundStyle(device.isLow ? Color.red : .secondary)
            }
            .layoutPriority(1)
            Spacer(minLength: 12)
            Text(pct(device.percent))
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(device.isLow ? Color.red : .primary)
            BatteryGlyph(percent: device.percent, charging: device.charging, low: device.isLow)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .frame(width: 350, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(device.name), \(device.percent) percent. \(partsLine.isEmpty ? "" : partsLine + ". ")\(status)")
    }

    private var partsLine: String {
        var bits = device.parts.map { "\($0.label) \(pct($0.percent))" }
        if let c = device.batteryCase { bits.append("Case \(pct(c.percent))" + (c.charging ? " ⚡︎" : "")) }
        return bits.joined(separator: " · ")
    }
}

final class HostedRow: NSView {
    init<V: View>(_ view: V) {
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        super.init(frame: NSRect(origin: .zero, size: size))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }
    required init?(coder: NSCoder) { nil }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var runLoopSource: CFRunLoopSource?
    var timer: Timer?
    var devices: [Device] = []

    var pinned: String? {
        get { UserDefaults.standard.string(forKey: "pinnedDevice") }
        set { UserDefaults.standard.set(newValue, forKey: "pinnedDevice") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item.autosaveName = "BluetoothBattery"   // remembers where you ⌘-drag it
        item.button?.imagePosition = .imageLeading
        menu.delegate = self
        item.menu = menu
        LEBatteries.shared.onChange = { [weak self] in self?.refresh() }

        // macOS calls this whenever a power source changes: a level, charging, a device coming or going
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue().refresh()
        }, ctx)?.takeRetainedValue() {
            runLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
        // and a regular look, which is also what counts use time
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                LevelTracker.shared.pause()
                self?.refresh()
            }
        }
        if !UserDefaults.standard.bool(forKey: "welcomed") {
            UserDefaults.standard.set(true, forKey: "welcomed")
            try? SMAppService.mainApp.register()   // on by default; untick Open at Login in the menu
        }
        refresh()
    }

    func refresh() {
        let fromMacOS = PowerSources.accessories()
        LEBatteries.shared.update(known: Set(fromMacOS.map(\.name)))
        devices = fromMacOS + LEBatteries.shared.devices()
        LevelTracker.shared.record(devices)
        updateButton()
    }

    func updateButton() {
        guard let button = item.button else { return }
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        guard let d = menuBarDevice(devices, pinned: pinned) else {
            let img = NSImage(systemSymbolName: Kind.other.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
            img?.isTemplate = true
            button.image = img
            button.attributedTitle = NSAttributedString()
            button.appearsDisabled = true
            button.setAccessibilityLabel("Bluetooth Battery: no devices")
            return
        }
        button.appearsDisabled = false
        let img = NSImage(systemSymbolName: d.kind.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        img?.isTemplate = true
        button.image = img

        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .baselineOffset: 0.5]
        if d.isLow { attrs[.foregroundColor] = NSColor.systemRed }
        let title = NSMutableAttributedString(string: " \(pct(d.percent))", attributes: attrs)
        if d.charging, let bolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "charging") {
            let a = NSTextAttachment()
            a.image = bolt.withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
            title.append(NSAttributedString(string: " "))
            title.append(NSAttributedString(attachment: a))
        }
        button.attributedTitle = title
        button.setAccessibilityLabel("\(d.name), \(d.percent) percent\(d.charging ? ", charging" : "")")
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()

        if #available(macOS 14.0, *) {
            menu.addItem(.sectionHeader(title: "Bluetooth Batteries"))
        } else {
            let h = NSMenuItem(title: "Bluetooth Batteries", action: nil, keyEquivalent: "")
            h.isEnabled = false
            menu.addItem(h)
        }

        if devices.isEmpty {
            let i = NSMenuItem(title: "No connected devices report a battery", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        } else {
            // lowest first, charging ones after the ones you're running down
            let sorted = devices.sorted { ($0.charging ? 1 : 0, $0.percent, $0.name) < ($1.charging ? 1 : 0, $1.percent, $1.name) }
            for d in sorted {
                let i = NSMenuItem()
                i.view = HostedRow(DeviceRow(device: d, status: statusLine(d)))
                i.title = d.name
                menu.addItem(i)
            }
        }

        menu.addItem(.separator())
        let show = NSMenuItem(title: "Show in Menu Bar", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let auto = action("Lowest Charge", #selector(pin(_:)))
        auto.state = (pinned == nil || !devices.contains { $0.id == pinned }) ? .on : .off
        sub.addItem(auto)
        if !devices.isEmpty { sub.addItem(.separator()) }
        for d in devices.sorted(by: { $0.name < $1.name }) {
            let i = action(d.name, #selector(pin(_:)))
            i.representedObject = d.id
            i.state = pinned == d.id ? .on : .off
            i.image = NSImage(systemSymbolName: d.kind.symbol, accessibilityDescription: nil)
            sub.addItem(i)
        }
        show.submenu = sub
        menu.addItem(show)
        menu.addItem(action("Bluetooth Settings…", #selector(openBluetoothSettings)))

        menu.addItem(.separator())
        let login = action("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(NSMenuItem(title: "Quit Bluetooth Battery", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q"))
    }

    private func action(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    @objc func pin(_ sender: NSMenuItem) {
        pinned = sender.representedObject as? String
        updateButton()
    }

    @objc func openBluetoothSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "Couldn't change Open at Login"
            a.informativeText = "\(error.localizedDescription) You can also change it in System Settings → General → Login Items."
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
    }
}

// --dump prints what the app sees, for checking from a terminal
if CommandLine.arguments.contains("--dump") {
    // give Bluetooth LE a few seconds to find and read headsets
    LEBatteries.shared.update(known: Set(PowerSources.accessories().map(\.name)))
    RunLoop.current.run(until: Date().addingTimeInterval(8))
    let devices = PowerSources.accessories() + LEBatteries.shared.devices()
    let pick = menuBarDevice(devices, pinned: nil)
    for d in devices {
        let parts = d.parts.map { "\($0.label) \($0.percent)%" } + (d.batteryCase.map { ["Case \($0.percent)%"] } ?? [])
        print("\(d.id == pick?.id ? "▶︎" : " ") \(d.name) [\(d.kind.rawValue) → \(d.kind.symbol)] \(d.percent)%"
              + (d.charging ? " charging" : "") + (parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))")
              + " — \(statusLine(d))")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

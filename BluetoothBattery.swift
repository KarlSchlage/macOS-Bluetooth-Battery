import Cocoa
import CoreBluetooth
import IOBluetooth
import IOKit.ps
import ServiceManagement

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

    private let lookupQueue = DispatchQueue(label: "BluetoothBattery.pairedDevices")
    private var lookingUp = false

    /// Classic devices that are connected but missing from macOS's own list (`known`).
    /// Asking IOBluetooth for paired devices can block for minutes on the main thread (it waits on
    /// Bluetooth internals that need it), so the lookup runs in the background.
    func update(known: Set<String>) {
        // The first call asks for Bluetooth access once; if it was turned down, stay out of the way.
        guard CBManager.authorization != .denied, CBManager.authorization != .restricted, !lookingUp else { return }
        lookingUp = true
        lookupQueue.async {
            var next: [String: Wanted] = [:]
            for d in IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [] where d.isConnected() {
                // Headsets and headphones only. A keyboard or mouse can briefly drop out of macOS's
                // battery list while it reconnects; connecting to it then would take it away from
                // macOS and stop it working, so input devices are never touched.
                guard d.deviceClassMajor == kBluetoothDeviceClassMajorAudio,
                      let name = d.name, !known.contains(name), let address = d.addressString else { continue }
                let bytes = address.split(whereSeparator: { $0 == "-" || $0 == ":" }).compactMap { UInt8($0, radix: 16) }
                next[name] = Wanted(name: name, addressTail: Array(bytes.suffix(3)),
                                    kind: Kind.detect(name: name, category: "headphones", vendor: nil, product: nil))
            }
            DispatchQueue.main.async { self.apply(next) }
        }
    }

    private func apply(_ next: [String: Wanted]) {
        lookingUp = false
        wanted = next
        let before = levels.count
        levels = levels.filter { next[$0.key] != nil }
        for (id, link) in links where next[link.name] == nil {
            central?.cancelPeripheralConnection(link.peripheral)
            links[id] = nil
        }
        if levels.count != before { onChange?() }   // a headset went away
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
        // Never anything that offers itself as a keyboard, mouse or other input device (HID over GATT)
        let services = (ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            + (ad[CBAdvertisementDataSolicitedServiceUUIDsKey] as? [CBUUID] ?? [])
        if services.contains(CBUUID(string: "1812")) { return }
        if let appearance = ad["kCBAdvDataAppearance"] as? Int, (0x03C0...0x03CF).contains(appearance) { return }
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
/// While it's still learning it says so, so the row doesn't look like the time went missing.
func statusLine(_ d: Device) -> String? {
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
    default: return d.isLow ? "Low battery · estimating time left…" : "Estimating time left…"
    }
}

// MARK: - Menu rows

/// "40 %" or "40%", as the Mac's region writes it
func pct(_ p: Int) -> String { (Double(p) / 100).formatted(.percent) }

/// How a row relates to the menu bar: shown there automatically, pinned there, or neither.
enum MenuBarRole { case none, lowest, pinned }

/// The device symbol in a soft circle, like the icons in Control Center. A template image, so the
/// menu tints it for light, dark and highlighted rows itself.
func deviceIcon(_ kind: Kind) -> NSImage {
    let size = NSSize(width: 26, height: 26)
    let symbol = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
    let img = NSImage(size: size, flipped: false) { rect in
        NSColor.black.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.25 : 0.1).setFill()
        NSBezierPath(ovalIn: rect).fill()
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            NSColor.black.setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)); ring.lineWidth = 1; ring.stroke()
        }
        if let symbol {
            let s = symbol.size
            symbol.draw(in: NSRect(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2, width: s.width, height: s.height))
        }
        return true
    }
    img.isTemplate = true
    return img
}

/// The line under a device's name: AirPods parts, then status. nil when there's nothing to say.
func detailLine(_ d: Device) -> String? {
    var bits = d.parts.map { "\($0.label) \(pct($0.percent))" }
    if let c = d.batteryCase { bits.append("Case \(pct(c.percent))" + (c.charging ? " ⚡︎" : "")) }
    var lines = bits.isEmpty ? [] : [bits.joined(separator: " · ")]
    if let status = statusLine(d) { lines.append(status) }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
}

/// Fills a standard menu item for a device. Standard items get the highlight, the keyboard and
/// VoiceOver from macOS for free; custom views in a menu get none of them.
func configure(_ i: NSMenuItem, _ d: Device, role: MenuBarRole) {
    i.image = deviceIcon(d.kind)
    // macOS 27 hides menu item images unless asked; here the icon says what the device is
    if #available(macOS 27.0, *) { i.preferredImageVisibility = .visible }
    i.title = d.name
    // the checkmark column says which device the menu bar shows: a pin if you chose it
    i.onStateImage = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "pinned to the menu bar")
    i.mixedStateImage = NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: "shown in the menu bar")
    i.state = role == .pinned ? .on : role == .lowest ? .mixed : .off
    let detail = detailLine(d)
    if #available(macOS 14.0, *) {
        i.subtitle = detail
        i.badge = NSMenuItemBadge(string: pct(d.percent) + (d.charging ? " ⚡︎" : ""))
    } else {
        i.title = "\(d.name)  \(pct(d.percent))" + (d.charging ? " ⚡︎" : "")
        i.toolTip = detail
    }
    var spoken = ["\(d.name), \(d.percent) percent"]
    if d.charging { spoken.append("charging") }
    if let detail { spoken.append(detail.replacingOccurrences(of: "\n", with: ". ")) }
    i.setAccessibilityLabel(spoken.joined(separator: ". "))
}

// MARK: - Updates

struct Release { let version: String; let notes: String; let dmgURL: URL; let pageURL: URL }

/// Checks GitHub Releases for a newer Bluetooth Battery and installs it in place.
/// The same updater as Battery Time's.
enum Updater {
    static let repo = "KarlSchlage/macOS-Bluetooth-Battery"
    static let assetName = "Bluetooth-Battery.dmg"
    static let appName = "Bluetooth Battery"
    static let bundleID = "local.bluetoothbattery"

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// true when `a` is a higher version than `b` ("1.10" > "1.9", "1.1.1" > "1.1")
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    /// Fetches the latest release. Calls back on the main queue with a release (nil when up to date) or an error.
    static func check(_ done: @escaping (Result<Release?, Error>) -> Void) {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("BluetoothBattery/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let result: Result<Release?, Error>
            if let err { result = .failure(err) }
            else if let data, (resp as? HTTPURLResponse)?.statusCode == 200,
                    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let tag = json["tag_name"] as? String,
                    let page = (json["html_url"] as? String).flatMap(URL.init(string:)) {
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                let assets = json["assets"] as? [[String: Any]] ?? []
                let dmg = assets.first { $0["name"] as? String == assetName }?["browser_download_url"] as? String
                if isNewer(version, than: currentVersion), let dmg, let url = URL(string: dmg) {
                    result = .success(Release(version: version, notes: json["body"] as? String ?? "", dmgURL: url, pageURL: page))
                } else {
                    result = .success(nil)
                }
            } else {
                result = .failure(fail("GitHub didn't return the latest release."))
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    static func fail(_ message: String) -> NSError {
        NSError(domain: "Updater", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @discardableResult
    static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// Downloads the release DMG and replaces the app at `appPath` with the one inside it.
    /// Runs the work in the background and calls back on the main queue (nil error = installed).
    static func install(_ release: Release, over appPath: String = Bundle.main.bundlePath, _ done: @escaping (Error?) -> Void) {
        URLSession.shared.downloadTask(with: release.dmgURL) { file, resp, err in
            // report only after the disk image is ejected and temp files are gone
            let error = replace(appPath, with: release, download: file, resp, err)
            DispatchQueue.main.async { done(error) }
        }.resume()
    }

    private static func replace(_ appPath: String, with release: Release, download file: URL?, _ resp: URLResponse?, _ err: Error?) -> Error? {
        guard let file, err == nil, (resp as? HTTPURLResponse)?.statusCode == 200 else {
            return err ?? fail("The download didn't complete.")
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("BluetoothBatteryUpdate-\(UUID().uuidString)")
        let dmg = work.appendingPathComponent(assetName), mount = work.appendingPathComponent("mnt")
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: mount, withIntermediateDirectories: true)
            try fm.moveItem(at: file, to: dmg)
        } catch { return error }

        guard run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-noautoopen", "-readonly", "-mountpoint", mount.path]) == 0 else {
            return fail("The downloaded disk image couldn't be opened.")
        }
        defer { run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

        // Make sure it's really Bluetooth Battery, the expected version, and intact
        let newApp = mount.appendingPathComponent("\(appName).app")
        let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == bundleID,
              info?["CFBundleShortVersionString"] as? String == release.version,
              run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path]) == 0 else {
            return fail("The downloaded app didn't pass its checks, so nothing was changed.")
        }

        // Copy next to the current app, then swap it in
        let target = URL(fileURLWithPath: appPath)
        let staged = target.deletingLastPathComponent().appendingPathComponent(".\(appName) update.app")
        try? fm.removeItem(at: staged)
        if run("/usr/bin/ditto", [newApp.path, staged.path]) == 0 {
            do {
                _ = try fm.replaceItemAt(target, withItemAt: staged)
                return nil
            } catch {
                try? fm.removeItem(at: staged)
            }
        }
        // Folder not writable by this user (e.g. /Applications for a standard user): ask for an admin password
        let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = "/bin/rm -rf \(q(staged.path)) && /usr/bin/ditto \(q(newApp.path)) \(q(staged.path)) && "
                  + "/bin/rm -rf \(q(target.path)) && /bin/mv \(q(staged.path)) \(q(target.path))"
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var adminErr: NSDictionary?
        DispatchQueue.main.sync {
            _ = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&adminErr)
        }
        return adminErr == nil ? nil : fail("\(appName) couldn't replace itself in \(target.deletingLastPathComponent().path).")
    }

    /// Starts the (new) app at `appPath` once this process has quit.
    static func relaunch(_ appPath: String = Bundle.main.bundlePath) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"", appPath]
        try? p.run()
        NSApp.terminate(nil)
    }

    /// Release notes as plain text: the "What's new" part, without Markdown.
    static func plainNotes(_ md: String) -> String {
        var lines = md.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { $0.hasPrefix("## What") }) { lines = Array(lines[(i + 1)...]) }
        return lines.map { line -> String in
            var l = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            if l.hasPrefix("- ") { l = "• " + l.dropFirst(2) }
            while l.hasPrefix("#") { l.removeFirst() }
            return l.trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var runLoopSource: CFRunLoopSource?
    var timers: [Timer] = []
    var devices: [Device] = []
    var menuIsOpen = false

    // Updates
    var availableUpdate: Release?
    var installing = false
    var checksAutomatically: Bool {
        get { UserDefaults.standard.object(forKey: "autoUpdateCheck") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoUpdateCheck") }
    }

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

        // macOS calls this whenever a power source changes: a level, charging, a device coming or going.
        // Common modes, so it also arrives while the menu is open.
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue().refresh()
        }, ctx)?.takeRetainedValue() {
            runLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        }
        // and a regular look, which is also what counts use time
        every(60) { [weak self] in self?.refresh() }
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

        // Look for updates shortly after launch, then once a day
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self.autoCheckForUpdates() }
        every(3600) { [weak self] in self?.autoCheckForUpdates() }
    }

    private func every(_ seconds: TimeInterval, _ block: @escaping () -> Void) {
        let t = Timer(timeInterval: seconds, repeats: true) { _ in block() }
        RunLoop.main.add(t, forMode: .common)
        timers.append(t)
    }

    /// Opening the app again (Finder, Spotlight) opens its menu, so it's never out of reach.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        item.button?.performClick(nil)
        return true
    }

    func refresh() {
        let fromMacOS = PowerSources.accessories()
        LEBatteries.shared.update(known: Set(fromMacOS.map(\.name)))
        devices = fromMacOS + LEBatteries.shared.devices()
        LevelTracker.shared.record(devices)
        updateButton()
        if menuIsOpen { updateOpenMenu() }
    }

    func updateButton() {
        guard let button = item.button else { return }
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let badge = availableUpdate != nil && !installing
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
        // a small dot when an update is waiting, like the badge on the menu item inside
        if badge {
            title.append(NSAttributedString(string: " •", attributes: [.font: font, .foregroundColor: NSColor.controlAccentColor]))
        }
        button.attributedTitle = title
        button.setAccessibilityLabel("\(d.name), \(d.percent) percent\(d.charging ? ", charging" : "")"
                                     + (badge ? ". Update available" : ""))
    }

    // MARK: Menu

    /// Lowest first, charging ones after the ones you're running down.
    private var sortedDevices: [Device] {
        devices.sorted { ($0.charging ? 1 : 0, $0.percent, $0.name) < ($1.charging ? 1 : 0, $1.percent, $1.name) }
    }

    private func role(of d: Device) -> MenuBarRole {
        guard menuBarDevice(devices, pinned: pinned)?.id == d.id else { return .none }
        return pinned == d.id ? .pinned : .lowest
    }

    func menuWillOpen(_ menu: NSMenu) { menuIsOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuIsOpen = false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        build(menu)
    }

    /// While the menu is open: update rows in place, or rebuild if devices came or went.
    private func updateOpenMenu() {
        let ids = sortedDevices.map(\.id)
        guard ids == menu.items.compactMap({ $0.representedObject as? String }) else { return build(menu) }
        for i in menu.items {
            guard let id = i.representedObject as? String, let d = devices.first(where: { $0.id == id }) else { continue }
            configure(i, d, role: role(of: d))
        }
    }

    private func build(_ menu: NSMenu) {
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
            for d in sortedDevices {
                // the row is the control: click a device to keep it in the menu bar, click it again to let go
                let i = action(d.name, #selector(toggleRowPin(_:)))
                i.representedObject = d.id
                configure(i, d, role: role(of: d))
                if #available(macOS 14.0, *) {   // on 13 the tooltip holds the detail line
                    i.toolTip = pinned == d.id ? "Click to show the lowest charge in the menu bar again"
                                               : "Click to keep \(d.name) in the menu bar"
                }
                menu.addItem(i)
            }
        }

        menu.addItem(.separator())
        if let p = pinned, devices.contains(where: { $0.id == p }) {
            menu.addItem(action("Show Lowest Charge in Menu Bar", #selector(unpin)))
        }
        menu.addItem(action("Bluetooth Settings…", #selector(openBluetoothSettings)))

        // the app's own items
        menu.addItem(.separator())
        if installing {
            let i = NSMenuItem(title: "Installing Update…", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        } else if let release = availableUpdate {
            let i = action("Install Bluetooth Battery \(release.version)…", #selector(installAvailableUpdate))
            if #available(macOS 14.0, *) { i.badge = .updates(count: 1) }
            menu.addItem(i)
        } else {
            menu.addItem(action("Check for Updates…", #selector(checkForUpdatesNow)))
        }
        let auto = action("Check for Updates Automatically", #selector(toggleAutoCheck))
        auto.state = checksAutomatically ? .on : .off
        menu.addItem(auto)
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

    @objc func toggleRowPin(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        pinned = pinned == id ? nil : id
        updateButton()
    }

    @objc func unpin() {
        pinned = nil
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
            alert("Couldn't Change Open at Login",
                  "\(error.localizedDescription) You can also change it in System Settings → General → Login Items.")
        }
    }

    // MARK: Updates

    @objc func toggleAutoCheck() {
        checksAutomatically.toggle()
        if checksAutomatically { autoCheckForUpdates() }
    }

    func autoCheckForUpdates() {
        guard checksAutomatically, !installing else { return }
        let last = UserDefaults.standard.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 23 * 3600 else { return }
        // Quiet on purpose: a found update shows up in the menu with a badge, never as an alert
        Updater.check { [weak self] result in
            guard let self, case .success(let release) = result else { return }
            self.checked(release)
        }
    }

    private func checked(_ release: Release?) {
        UserDefaults.standard.set(Date(), forKey: "lastUpdateCheck")
        availableUpdate = release
        updateButton()
    }

    /// From the menu: you asked, so say what was found either way.
    @objc func checkForUpdatesNow() {
        Updater.check { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.alert("Couldn't Check for Updates", error.localizedDescription)
            case .success(let release):
                self.checked(release)
                if release == nil {
                    self.alert("Bluetooth Battery Is Up to Date", "You have the latest version, \(Updater.currentVersion).")
                } else {
                    self.installAvailableUpdate()
                }
            }
        }
    }

    /// Confirm with the release notes first.
    @objc func installAvailableUpdate() {
        guard let release = availableUpdate, !installing else { return }
        let a = NSAlert()
        a.messageText = "Install Bluetooth Battery \(release.version)?"
        let notes = Updater.plainNotes(release.notes)
        a.informativeText = (notes.isEmpty ? "" : notes + "\n\n") + "You have \(Updater.currentVersion)."
        a.addButton(withTitle: "Install and Relaunch")
        a.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { install(release) }
    }

    func install(_ release: Release) {
        installing = true
        updateButton()
        Updater.install(release) { [weak self] error in
            guard let self else { return }
            guard let error else { return Updater.relaunch() }
            self.installing = false
            self.updateButton()
            let a = NSAlert()
            a.messageText = "Couldn't Install Bluetooth Battery \(release.version)"
            a.informativeText = error.localizedDescription
            a.addButton(withTitle: "Open Download Page"); a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(release.pageURL) }
        }
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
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
              + (statusLine(d).map { " — " + $0 } ?? ""))
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

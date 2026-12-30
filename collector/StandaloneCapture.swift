import Cocoa
import Carbon
import Combine
import IOKit.hid

// Standalone policy. No access to DeskCat's live database. Yield to the old
// collector until its statistics are explicitly disabled; privacy is respected.
enum DeskCatFeatures {
    enum Feature { case dailyRewards }
    static func enabled(_ feature: Feature) -> Bool { false }
    static func allowsMetric(_ category: String, source: String) -> Bool {
        UserDefaults.standard.bool(forKey: "standaloneCaptureEnabled")
    }
}
struct DeskCatCaptureDistanceSample: Sendable {
    let category: String
    let name: String
    let source: String
    let timeMS: Int64
    let count: Int64
}

@MainActor
final class StandaloneCapture: NSObject, ObservableObject {
    static let shared = StandaloneCapture()
    @Published private(set) var status = "未启动"
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "standaloneCaptureEnabled")
    private var store: DeskCatStatisticsStore?
    private var collector: DeskCatInputCollector?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var timer: Timer?
    private var held = Set<Int>()
    private var specials: [String: TimeInterval] = [:]
    private var specialHIDHeld = Set<UInt64>()
    private var clipboardRevision = NSPasteboard.general.changeCount
    private var clipboardCandidate: (revision: Int, observed: TimeInterval)?
    private let appActivity = StandaloneAppActivity()
    private let controllers = StandaloneControllers()
    private var mouseAt: TimeInterval = -100
    private var padAt: TimeInterval = -100
    private var hidManagers: [IOHIDManager] = []
    private let physicalMotion = DeskCatPhysicalMotion()
    private var lastScrollAt: [String: TimeInterval] = [:]
    private var monitors: [Any] = []
    private var active = false
    @Published private(set) var rawPadEnabled = UserDefaults.standard.bool(forKey: "standaloneRawPadEnabled")
    @Published private(set) var rawPadStatus = "未启用"
    private let rawPad = RawTrackpadCapture.shared

    private var mayCapture: Bool {
        guard enabled else { return false }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.local.keycat").isEmpty {
            let legacy = UserDefaults(suiteName: "com.local.keycat")
            if legacy?.bool(forKey: "privacy") == true { return false }
            // A running old collector owns the stream by default.
            guard legacy?.object(forKey: "deskcat.feature.inputStatistics") as? Bool == false,
                  legacy?.object(forKey: "deskcat.feature.appActivity") as? Bool == false else { return false }
        }
        return true
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }
    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: "standaloneCaptureEnabled")
        if value && !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        tick()
    }
    func setRawPadEnabled(_ value: Bool) {
        rawPadEnabled = value
        UserDefaults.standard.set(value, forKey: "standaloneRawPadEnabled")
        if active { configureRawPad() }
    }
    private func configureRawPad() {
        if !rawPadEnabled { rawPad.stop(); collector?.resetSessions(); rawPadStatus = "未启用"; return }
        rawPad.onFrame = { [weak self] points, timestamp, frame in
            guard let self, self.active, self.mayCapture else { return }
            if !points.isEmpty { self.padAt = ProcessInfo.processInfo.systemUptime }
            self.physicalMotion.trackpad(points, timestamp: timestamp, frame: frame, recording: true)
            self.collector?.rawContacts(points.count)
        }
        rawPad.onGesture = { [weak self] kind in
            guard let self, self.active, self.mayCapture else { return }
            self.collector?.popup(kind)
        }
        rawPad.onContact = { [weak self] fingers, seconds in
            guard let self, self.active, self.mayCapture, fingers > 0 else { return }
            if fingers > 1 { self.store?.record("trackpad_contact", "\(fingers)-finger session", "trackpad") }
            let milliseconds = Int64((seconds * 1000).rounded())
            if milliseconds > 0 {
                var remaining = milliseconds
                while remaining > 0 {
                    let amount = min(remaining, 1_000_000)
                    self.store?.record("trackpad_contact_ms", "\(fingers)-finger session", "trackpad", count: amount)
                    remaining -= amount
                }
            }
        }
        rawPadStatus = rawPad.start() ? "原始触点采集中" : "原始触点不可用"
    }
    func stop() {
        timer?.invalidate(); timer = nil
        detach()
        store?.finish(); store = nil; collector = nil
    }

    private func detach() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil; tap = nil
        rawPad.stop(); rawPadStatus = rawPadEnabled ? "已暂停" : "未启用"
        for manager in hidManagers {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(0))
        }
        hidManagers.removeAll()
        physicalMotion.setRecording(false)
        physicalMotion.flush(force: true) { [weak self] bucket, count in
            self?.store?.record(bucket.metric.category, bucket.metric.name, bucket.metric.source, timeMS: bucket.timeMS, count: count)
        }
        mouseAt = -100; padAt = -100; lastScrollAt.removeAll()
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        held.removeAll(); specials.removeAll(); specialHIDHeld.removeAll(); collector?.resetSessions()
        clipboardCandidate = nil
        appActivity.stop()
        controllers.stop()
        active = false
    }
    private func attach() -> Bool {
        if tap != nil { return true }
        let mask = [CGEventType.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown,
                    .otherMouseDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged,
                    .otherMouseDragged, .scrollWheel].reduce(CGEventMask(0)) {
            $0 | (CGEventMask(1) << $1.rawValue)
        } | (CGEventMask(1) << 14)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: standaloneEventCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let s = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0) else { return false }
        tap = t; source = s
        CFRunLoopAddSource(CFRunLoopGetMain(), s, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        attachHID()
        attachSpecialHID()
        let gestureMask: NSEvent.EventTypeMask = [.magnify, .rotate, .swipe, .smartMagnify]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: gestureMask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.gesture(event) }
        }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: gestureMask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.gesture(event) }
            return event
        }) { monitors.append(monitor) }
        return true
    }
    private func tick() {
        guard mayCapture else {
            if active { detach() }
            status = enabled ? "暂停：原 DeskCat 仍负责采集或已开启隐私模式" : "采集已暂停"
            return
        }
        guard CGPreflightListenEventAccess() else {
            if active { detach() }; status = "需要输入监控权限"; return
        }
        if store == nil {
            let folder = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/KeyCat Stats", isDirectory: true)
            do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]) }
            catch { status = "无法建立本地数据库目录"; return }
            let db = DeskCatStatisticsStore(url: folder.appendingPathComponent("StatsStatistics.sqlite"))
            store = db; collector = DeskCatInputCollector(store: db)
        }
        guard attach() else { status = "无法建立输入监听"; return }
        let wasActive = active
        active = true; status = "独立采集中"
        if !wasActive {
            clipboardRevision = NSPasteboard.general.changeCount
            clipboardCandidate = nil
            configureRawPad()
            if let store {
                let allowed: () -> Bool = { [weak self] in self?.active == true && self?.mayCapture == true }
                appActivity.start(store: store, enabled: allowed)
                controllers.start(store: store, allowed: allowed)
            }
        }
        physicalMotion.finishReports()
        physicalMotion.flush { [weak self] bucket, count in
            self?.store?.record(bucket.metric.category, bucket.metric.name, bucket.metric.source, timeMS: bucket.timeMS, count: count)
        }
        appActivity.tick()
        pollClipboardCounts()
    }
    private func pollClipboardCounts() {
        let pasteboard = NSPasteboard.general
        let revision = pasteboard.changeCount
        guard !IsSecureEventInputEnabled() else {
            clipboardRevision = revision; clipboardCandidate = nil; return
        }
        guard revision != clipboardRevision else { clipboardCandidate = nil; return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let candidate = clipboardCandidate, candidate.revision == revision else {
            clipboardCandidate = (revision, now); return
        }
        guard now - candidate.observed >= 0.04 else { return }
        // Inspect advertised types only. The existing, separately configured
        // ClipboardAgent owns original content archiving.
        let types = Set((pasteboard.types ?? []).map(\.rawValue))
        guard pasteboard.changeCount == revision else { return }
        clipboardRevision = revision; clipboardCandidate = nil
        let privateTypes: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"]
        guard !types.isEmpty, types.isDisjoint(with: privateTypes) else { return }
        let files: Set<String> = ["public.file-url", "NSFilenamesPboardType"]
        let images: Set<String> = ["public.png", "public.jpeg", "public.heic", "public.heif", "public.tiff", "public.webp", "public.image", "com.compuserve.gif"]
        let texts: Set<String> = ["public.utf8-plain-text", "public.utf16-plain-text", "public.plain-text", "public.text", "public.rtf", "public.html", "public.url", "NSStringPboardType"]
        let kind = !types.isDisjoint(with: files) ? "files" : !types.isDisjoint(with: images) ? "image" : !types.isDisjoint(with: texts) ? "text" : "other"
        collector?.clipboard(kind)
    }
    private func attachHID() {
        // Observe only (no device seizure). Mouse and Magic Trackpad matching
        // follows DeskCat's tested hardware; other devices remain unattributed.
        for (isPad, vendor, product) in [(false, 0x046D, 0xB034), (true, 0x004C, 0x0265)] {
            let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(0))
            IOHIDManagerSetDeviceMatching(m, ["VendorID": vendor, "ProductID": product] as CFDictionary)
            let elements = [["UsagePage":1,"Usage":0x30],["UsagePage":1,"Usage":0x31],
                            ["UsagePage":1,"Usage":0x38],["UsagePage":9],["UsagePage":12,"Usage":0x238]]
            IOHIDManagerSetInputValueMatchingMultiple(m, elements as CFArray)
            IOHIDManagerRegisterInputValueCallback(m, isPad ? standalonePadHID : standaloneMouseHID,
                Unmanaged.passUnretained(self).toOpaque())
            IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            if IOHIDManagerOpen(m, IOOptionBits(0)) == kIOReturnSuccess { hidManagers.append(m) }
            else { IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) }
        }
    }
    private func attachSpecialHID() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(0))
        let devices = [["VendorID":0x004C,"ProductID":0x029C],["DeviceUsagePage":1,"DeviceUsage":6],["DeviceUsagePage":1,"DeviceUsage":0x80],["DeviceUsagePage":12,"DeviceUsage":1],["DeviceUsagePage":0xFF00],["DeviceUsagePage":0xFF01]]
        IOHIDManagerSetDeviceMatchingMultiple(manager, devices as CFArray)
        let elements = specialUsages.keys.map { ["UsagePage":Int($0 >> 16),"Usage":Int($0 & 0xffff)] }
        IOHIDManagerSetInputValueMatchingMultiple(manager, elements as CFArray)
        IOHIDManagerRegisterInputValueCallback(manager, standaloneSpecialHID, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        if IOHIDManagerOpen(manager, IOOptionBits(0)) == kIOReturnSuccess { hidManagers.append(manager) }
        else { IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) }
    }
    fileprivate func specialHID(_ value: IOHIDValue) {
        guard active, mayCapture, !IsSecureEventInputEnabled(), IOHIDValueGetLength(value) <= MemoryLayout<Int>.size else { return }
        let element = IOHIDValueGetElement(value)
        let id = (IOHIDElementGetUsagePage(element) << 16) | IOHIDElementGetUsage(element)
        guard let name = specialUsages[id] else { return }
        let device: IOHIDDevice? = IOHIDElementGetDevice(element)
        let service = device.map { IOHIDDeviceGetService($0) } ?? 0
        let key = (UInt64(service) << 32) | UInt64(id)
        if IOHIDValueGetIntegerValue(value) == 0 { specialHIDHeld.remove(key); return }
        guard specialHIDHeld.insert(key).inserted else { return }
        special(name)
    }
    fileprivate func hid(_ value: IOHIDValue, isPad: Bool) {
        guard active, mayCapture, IOHIDValueGetLength(value) <= MemoryLayout<Int>.size else { return }
        let element = IOHIDValueGetElement(value)
        let usage = IOHIDElementGetUsage(element), page = IOHIDElementGetUsagePage(element)
        let v = IOHIDValueGetIntegerValue(value)
        let now = ProcessInfo.processInfo.systemUptime
        if v != 0 { if isPad { padAt = now } else { mouseAt = now } }
        if !isPad, page == 1, usage == 0x30 || usage == 0x31, IOHIDElementIsRelative(element),
           let device = IOHIDElementGetDevice(element) {
            let service = IOHIDDeviceGetService(device)
            if service != 0 {
                physicalMotion.mouse(device: service, report: IOHIDElementGetReportID(element),
                    stamp: IOHIDValueGetTimeStamp(value), axis: usage, value: Double(v), recording: true)
            }
        }
    }
    private func pointerSource(_ event: CGEvent) -> String {
        let now = ProcessInfo.processInfo.systemUptime
        if NSEvent(cgEvent: event)?.subtype == .touch { return "trackpad" }
        if now - mouseAt < 0.12 && mouseAt >= padAt { return "mouse" }
        if now - padAt < 0.12 { return "trackpad" }
        return "pointer_unknown"
    }
    private func special(_ name: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - (specials[name] ?? -100) >= 0.10 else { return }
        specials[name] = now; collector?.special(name)
    }
    private func gesture(_ event: NSEvent) {
        guard active, mayCapture else { return }
        // Raw contact recognition and AppKit must not both count the same gesture.
        if rawPad.running && event.type != .smartMagnify { return }
        switch event.type {
        case .magnify: collector?.popup("PadZoom")
        case .rotate: collector?.popup("PadRotate")
        case .swipe: collector?.popup("PadSwipe")
        case .smartMagnify: collector?.popup("PadSmartZoom")
        default: break
        }
    }
    private func distance(_ category: String, _ name: String, _ amount: Double, source: String) {
        guard amount.isFinite, amount > 0, amount < 1000 else { return }
        let count = Int64((amount * 1000).rounded())
        guard count > 0 else { return }
        store?.record(category, name, source, count: count)
    }
    fileprivate func event(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }; return
        }
        guard active, mayCapture else { return }
        if event.getIntegerValueField(.eventSourceUserData) == 0x4B4341544A4F59 { return }
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyDown || type == .flagsChanged || type.rawValue == 14 {
            guard !IsSecureEventInputEnabled() else { held.removeAll(); return }
        }
        if type.rawValue == 14 {
            guard let native = NSEvent(cgEvent: event), native.subtype.rawValue == 8 else { return }
            let data = native.data1
            guard ((data >> 8) & 0xff) == 0x0a, (data & 1) == 0 else { return }
            let mapping = [3:"F1",2:"F2",4:"CapsLock",18:"F7",20:"F7",16:"F8",17:"F9",19:"F9",7:"F10",1:"F11",0:"F12"]
            if let key = mapping[(data >> 16) & 0xffff] { special(key) }
            return
        }
        switch type {
        case .keyDown:
            collector?.keyDown(code, event: event, fnHeld: held.contains(63))
            let function = [122:"F1",120:"F2",99:"F3",118:"F4",96:"F5",97:"F6",98:"F7",100:"F8",101:"F9",109:"F10",103:"F11",111:"F12"]
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0, let name = function[code] { special(name) }
            if code == 9 && event.flags.contains(.maskCommand) && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { collector?.clipboard("paste") }
        case .flagsChanged:
            if code == 57 { special("CapsLock"); return }
            guard [54,55,56,58,59,60,61,62,63].contains(code) else { return }
            let down = CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code))
            if down { if held.insert(code).inserted { collector?.modifier(code) } }
            else { held.remove(code) }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // Quartz alone cannot identify the physical device. Do not label
            // trackpad clicks as mouse clicks or fabricate device attribution.
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            let device = pointerSource(event)
            let name = [0:"Left button",1:"Right button",2:"Middle button",3:"Back",4:"Forward"][button] ?? "Button \(button)"
            if device == "trackpad" { collector?.popup(button == 1 ? "PadRight" : "PadTap") }
            else {
                let category = device == "mouse" ? "mouse_click" : "pointer_click"
                store?.record(category, name, device)
                if let store { StandaloneAppActivity.recordInput(store: store, category: category, count: 1) }
            }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            distance("pointer_distance_mpt", "Movement (0.001 pt)", hypot(event.getDoubleValueField(.mouseEventDeltaX), event.getDoubleValueField(.mouseEventDeltaY)), source:pointerSource(event))
        case .scrollWheel:
            guard let native = NSEvent(cgEvent: event) else { return }
            guard native.momentumPhase.isEmpty else { return }
            let device = pointerSource(event)
            let now = ProcessInfo.processInfo.systemUptime
            let horizontal = abs(native.scrollingDeltaX) > abs(native.scrollingDeltaY)
            let last = lastScrollAt[device] ?? -100
            lastScrollAt[device] = now
            if now - last > 0.35 {
                if device == "trackpad" { collector?.popup("PadVertical") }
                else {
                    let category = device == "mouse" ? "mouse_scroll" : "pointer_scroll"
                    store?.record(category, horizontal ? "Horizontal" : "Vertical", device)
                    if let store { StandaloneAppActivity.recordInput(store: store, category: category, count: 1) }
                }
            }
            let category = native.hasPreciseScrollingDeltas ? "scroll_distance_mpt" : "scroll_distance_mline"
            let unit = native.hasPreciseScrollingDeltas ? "0.001 pt" : "0.001 line"
            distance(category, "Horizontal (\(unit))", abs(Double(native.scrollingDeltaX)), source:pointerSource(event))
            distance(category, "Vertical (\(unit))", abs(Double(native.scrollingDeltaY)), source:pointerSource(event))
        default: break
        }
    }
}
private let standaloneEventCallback: CGEventTapCallBack = { _, type, event, context in
    if let context {
        MainActor.assumeIsolated {
            Unmanaged<StandaloneCapture>.fromOpaque(context).takeUnretainedValue().event(type, event)
        }
    }
    return Unmanaged.passUnretained(event)
}

private let standaloneMouseHID: IOHIDValueCallback = { context, result, _, value in
    guard result == kIOReturnSuccess, let context else { return }
    MainActor.assumeIsolated { Unmanaged<StandaloneCapture>.fromOpaque(context).takeUnretainedValue().hid(value, isPad: false) }
}
private let standalonePadHID: IOHIDValueCallback = { context, result, _, value in
    guard result == kIOReturnSuccess, let context else { return }
    MainActor.assumeIsolated { Unmanaged<StandaloneCapture>.fromOpaque(context).takeUnretainedValue().hid(value, isPad: true) }
}

private let specialUsages: [UInt32: String] = [
    // Keyboard / Keypad
    0x00070039: "CapsLock",
    0x00070090: "CapsLock",
    0x00070091: "CapsLock",
    0x0007003A: "F1",
    0x0007003B: "F2",
    0x0007003C: "F3",
    0x0007003D: "F4",
    0x0007003E: "F5",
    0x0007003F: "F6",
    0x00070040: "F7",
    0x00070041: "F8",
    0x00070042: "F9",
    0x00070043: "F10",
    0x00070044: "F11",
    0x00070045: "F12",

    // Consumer controls
    0x000C019E: "ScreenLock",
    0x000C0070: "F1",
    0x000C006F: "F2",
    0x000C029F: "F3",
    0x000C0221: "F4",
    0x000C00CF: "F5",
    0x000C00B6: "F7",
    0x000C00B4: "F7",
    0x000C00CD: "F8",
    0x000C00B5: "F9",
    0x000C00B3: "F9",
    0x000C00E2: "F10",
    0x000C00EA: "F11",
    0x000C00E9: "F12",

    // Generic Desktop
    0x0001009B: "F6",

    // Apple Vendor Keyboard
    0xFF010010: "F3",
    0xFF010001: "F4",
    0xFF010004: "F4",
    0xFF010020: "F2",
    0xFF010021: "F1",
    0xFF010030: "CapsLock",

    // Apple Vendor Top Case
    0xFF000004: "F2",
    0xFF000005: "F1"
]
private let standaloneSpecialHID: IOHIDValueCallback = { context, result, _, value in
    guard result == kIOReturnSuccess, let context else { return }
    MainActor.assumeIsolated { Unmanaged<StandaloneCapture>.fromOpaque(context).takeUnretainedValue().specialHID(value) }
}
